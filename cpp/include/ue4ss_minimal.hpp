#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#define RC_UE4SS_API __declspec(dllimport)
#define SM_MOD_EXPORT extern "C" __declspec(dllexport)

namespace RC
{
    using StringType = std::wstring;
    using StringViewType = std::wstring_view;

    namespace GUI
    {
        class GUITab;
    }

    namespace LuaMadeSimple
    {
        class Lua
        {
          public:
            using LuaFunction = int (*)(const Lua&);

            RC_UE4SS_API void register_function(const std::string& name, const LuaFunction& func) const;
            RC_UE4SS_API int get_stack_size() const;
            RC_UE4SS_API std::string_view get_string(int stack_index = 1) const;
            RC_UE4SS_API int64_t get_integer(int stack_index = 1) const;
            RC_UE4SS_API double get_number(int stack_index = 1) const;
            RC_UE4SS_API bool get_bool(int stack_index = 1) const;
            RC_UE4SS_API bool is_string(int stack_index = 1) const;
            RC_UE4SS_API bool is_integer(int stack_index = 1) const;
            RC_UE4SS_API bool is_number(int stack_index = 1) const;
            RC_UE4SS_API bool is_bool(int stack_index = 1) const;
            RC_UE4SS_API void set_string(const char* str, size_t len) const;
            RC_UE4SS_API void set_integer(int64_t val) const;
            RC_UE4SS_API void set_number(double val) const;
            RC_UE4SS_API void set_bool(bool val) const;
            RC_UE4SS_API void set_nil() const;
        };
    } // namespace LuaMadeSimple

    class CppUserModBase;
    using ModEvent_OnLuaStartSelf = void (*)(CppUserModBase*,
                                             LuaMadeSimple::Lua&,
                                             LuaMadeSimple::Lua&,
                                             LuaMadeSimple::Lua&,
                                             LuaMadeSimple::Lua*);

    // Exact ABI-matching base class for RE-UE4SS v3.0.1 (cdbc0b66, MSVC /MD Release).
    // Uses non-virtual register_on_lua_start so we never depend on virtual-method slot ordering
    // beyond the standard virtual destructor.
    class CppUserModBase
    {
      protected:
        std::vector<std::shared_ptr<GUI::GUITab>> GUITabs{};

      public:
        StringType ModName{};
        StringType ModVersion{};
        StringType ModDescription{};
        StringType ModAuthors{};
        StringType ModIntendedSDKVersion{};

      public:
        RC_UE4SS_API CppUserModBase();
        RC_UE4SS_API virtual ~CppUserModBase();

      protected:
        RC_UE4SS_API void register_on_lua_start(ModEvent_OnLuaStartSelf);

      public:
        void attach_on_lua_start(ModEvent_OnLuaStartSelf cb)
        {
            register_on_lua_start(cb);
        }
    };
} // namespace RC
