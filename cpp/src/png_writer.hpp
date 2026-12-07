#pragma once

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace SMNative
{
    // Ultra-fast zero-dependency uncompressed 32-bit RGBA PNG writer.
    // Uses stored deflate blocks (BTYPE=00) so encoding a 2048x2048 RGBA image takes ~2ms
    // while preserving full 32-bit alpha transparency for Unreal's ImportFileAsTexture2D.
    class FastPngWriter
    {
      public:
        static bool WriteRGBA(const std::string& path, int width, int height, const uint8_t* rgba)
        {
            if (width <= 0 || height <= 0 || !rgba) return false;

            const size_t rowBytes = static_cast<size_t>(width) * 4;
            const size_t rawRowBytes = rowBytes + 1; // 1 filter byte (0 = None) per scanline
            const size_t totalRaw = rawRowBytes * static_cast<size_t>(height);

            // Calculate number of 65535-byte stored deflate blocks
            const size_t maxBlock = 65535;
            const size_t numBlocks = (totalRaw + maxBlock - 1) / maxBlock;
            const size_t zlibSize = 2 + totalRaw + numBlocks * 5 + 4;

            std::vector<uint8_t> out;
            out.reserve(8 + 25 + 12 + zlibSize + 12);

            // PNG signature
            static const uint8_t sig[8] = { 137, 80, 78, 71, 13, 10, 26, 10 };
            out.insert(out.end(), sig, sig + 8);

            // IHDR chunk
            uint8_t ihdr[13];
            PutBE32(ihdr + 0, static_cast<uint32_t>(width));
            PutBE32(ihdr + 4, static_cast<uint32_t>(height));
            ihdr[8] = 8;  // bit depth
            ihdr[9] = 6;  // color type: RGBA
            ihdr[10] = 0; // compression
            ihdr[11] = 0; // filter
            ihdr[12] = 0; // interlace
            AppendChunk(out, "IHDR", ihdr, 13);

            // IDAT chunk (zlib header + stored deflate blocks + Adler32)
            std::vector<uint8_t> zlib;
            zlib.reserve(zlibSize);
            zlib.push_back(0x78); // CMF: deflate, 32K window
            zlib.push_back(0x01); // FLG: no dict, check bits

            // Build raw scanline stream in-place while emitting stored blocks & computing Adler32
            uint32_t s1 = 1, s2 = 0;
            size_t rawPos = 0;
            int curY = 0;
            size_t curXByte = 0; // 0 = filter byte, 1..rowBytes = pixel bytes

            while (rawPos < totalRaw)
            {
                size_t rem = totalRaw - rawPos;
                size_t blk = (rem < maxBlock) ? rem : maxBlock;
                uint8_t finalFlag = (rawPos + blk >= totalRaw) ? 1 : 0;

                zlib.push_back(finalFlag);
                uint16_t len16 = static_cast<uint16_t>(blk);
                uint16_t nlen16 = static_cast<uint16_t>(~len16);
                zlib.push_back(static_cast<uint8_t>(len16 & 0xFF));
                zlib.push_back(static_cast<uint8_t>((len16 >> 8) & 0xFF));
                zlib.push_back(static_cast<uint8_t>(nlen16 & 0xFF));
                zlib.push_back(static_cast<uint8_t>((nlen16 >> 8) & 0xFF));

                size_t blkStart = zlib.size();
                zlib.resize(blkStart + blk);
                uint8_t* dst = zlib.data() + blkStart;

                size_t copied = 0;
                while (copied < blk)
                {
                    if (curXByte == 0)
                    {
                        dst[copied++] = 0; // filter type = None
                        curXByte = 1;
                    }
                    else
                    {
                        size_t rowRem = rowBytes - (curXByte - 1);
                        size_t take = blk - copied;
                        if (take > rowRem) take = rowRem;
                        const uint8_t* src = rgba + static_cast<size_t>(curY) * rowBytes + (curXByte - 1);
                        std::memcpy(dst + copied, src, take);
                        copied += take;
                        curXByte += take;
                        if (curXByte > rowBytes)
                        {
                            curXByte = 0;
                            curY++;
                        }
                    }
                }

                // Update Adler32 over this block
                UpdateAdler32(dst, blk, s1, s2);
                rawPos += blk;
            }

            uint32_t adler = (s2 << 16) | s1;
            uint8_t adlerBytes[4];
            PutBE32(adlerBytes, adler);
            zlib.insert(zlib.end(), adlerBytes, adlerBytes + 4);

            AppendChunk(out, "IDAT", zlib.data(), zlib.size());
            AppendChunk(out, "IEND", nullptr, 0);

            // Atomic write: write to temp file then rename so UE never reads a half-written PNG
            std::string tmpPath = path + ".tmp";
            FILE* f = nullptr;
            if (fopen_s(&f, tmpPath.c_str(), "wb") != 0 || !f) return false;
            size_t written = std::fwrite(out.data(), 1, out.size(), f);
            std::fclose(f);
            if (written != out.size())
            {
                std::remove(tmpPath.c_str());
                return false;
            }
            std::remove(path.c_str());
            if (std::rename(tmpPath.c_str(), path.c_str()) != 0)
            {
                // Fallback direct write
                if (fopen_s(&f, path.c_str(), "wb") != 0 || !f) return false;
                written = std::fwrite(out.data(), 1, out.size(), f);
                std::fclose(f);
                std::remove(tmpPath.c_str());
                return written == out.size();
            }
            return true;
        }

      private:
        static void PutBE32(uint8_t* p, uint32_t v)
        {
            p[0] = static_cast<uint8_t>((v >> 24) & 0xFF);
            p[1] = static_cast<uint8_t>((v >> 16) & 0xFF);
            p[2] = static_cast<uint8_t>((v >> 8) & 0xFF);
            p[3] = static_cast<uint8_t>(v & 0xFF);
        }

        static const uint32_t* GetCrcTable()
        {
            static uint32_t table[256];
            static bool inited = false;
            if (!inited)
            {
                for (uint32_t n = 0; n < 256; ++n)
                {
                    uint32_t c = n;
                    for (int k = 0; k < 8; ++k)
                    {
                        c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                    }
                    table[n] = c;
                }
                inited = true;
            }
            return table;
        }

        static uint32_t Crc32(uint32_t crc, const uint8_t* data, size_t len)
        {
            const uint32_t* tbl = GetCrcTable();
            uint32_t c = crc ^ 0xFFFFFFFFu;
            for (size_t i = 0; i < len; ++i)
            {
                c = tbl[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
            }
            return c ^ 0xFFFFFFFFu;
        }

        static void UpdateAdler32(const uint8_t* data, size_t len, uint32_t& s1, uint32_t& s2)
        {
            constexpr uint32_t MOD = 65521;
            size_t i = 0;
            while (i < len)
            {
                size_t chunk = (len - i > 5552) ? 5552 : (len - i);
                for (size_t k = 0; k < chunk; ++k)
                {
                    s1 += data[i + k];
                    s2 += s1;
                }
                s1 %= MOD;
                s2 %= MOD;
                i += chunk;
            }
        }

        static void AppendChunk(std::vector<uint8_t>& out, const char type[4], const uint8_t* data, size_t len)
        {
            uint8_t hdr[8];
            PutBE32(hdr, static_cast<uint32_t>(len));
            std::memcpy(hdr + 4, type, 4);
            out.insert(out.end(), hdr, hdr + 8);
            if (data && len > 0)
            {
                out.insert(out.end(), data, data + len);
            }
            uint32_t crc = Crc32(0, reinterpret_cast<const uint8_t*>(type), 4);
            if (data && len > 0)
            {
                crc = Crc32(crc, data, len);
            }
            uint8_t crcBytes[4];
            PutBE32(crcBytes, crc);
            out.insert(out.end(), crcBytes, crcBytes + 4);
        }
    };
} // namespace SMNative
