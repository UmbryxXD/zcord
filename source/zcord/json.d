/// Reflection based JSON <-> struct mapping used by every zcord model.
///
/// Field names are converted from camelCase to snake_case automatically
/// (`globalName` <-> `global_name`). A trailing underscore is dropped, so a
/// field called `type_` maps to `type`. Use `@JsonName("x")` to override.
module zcord.json;

import std.json;
import std.traits;
import std.typecons : Nullable;
import std.conv : to, ConvException;
import std.ascii : isUpper, toLower;
import zcord.snowflake;

public import std.json : JSONValue, JSONType, parseJSON, JSONException;

/// Override the JSON key of a field.
struct JsonName
{
    string name;
}

/// Never (de)serialise this field.
enum JsonIgnore;

/// Serialise this field even when it equals its `.init` value.
enum JsonAlways;

/// `fooBarBaz` -> `foo_bar_baz`, `type_` -> `type`.
string toSnakeCase(string s) pure @safe
{
    if (s.length && s[$ - 1] == '_')
        s = s[0 .. $ - 1];
    string r;
    foreach (i, c; s)
    {
        if (isUpper(c))
        {
            if (i > 0)
                r ~= '_';
            r ~= toLower(c);
        }
        else
            r ~= c;
    }
    return r;
}

/// `MESSAGE_CREATE` -> `messageCreate`.
string eventNameToCamel(string s) pure @safe
{
    string r;
    bool up = false;
    foreach (c; s)
    {
        if (c == '_')
        {
            up = true;
            continue;
        }
        if (up)
        {
            r ~= c;
            up = false;
        }
        else
            r ~= toLower(c);
    }
    return r;
}

@safe pure unittest
{
    assert(toSnakeCase("globalName") == "global_name");
    assert(toSnakeCase("type_") == "type");
    assert(toSnakeCase("id") == "id");
    assert(eventNameToCamel("MESSAGE_CREATE") == "messageCreate");
    assert(eventNameToCamel("READY") == "ready");
    assert(eventNameToCamel("GUILD_SCHEDULED_EVENT_CREATE") == "guildScheduledEventCreate");
}

private template jsonKey(T, string member)
{
    static if (hasUDA!(__traits(getMember, T, member), JsonName))
        enum jsonKey = getUDAs!(__traits(getMember, T, member), JsonName)[0].name;
    else
        enum jsonKey = toSnakeCase(member);
}

private enum isNullable(T) = is(T : Nullable!U, U);

/// Build a `T` from JSON. Missing or `null` keys leave the field at its default.
T fromJson(T)(JSONValue v)
{
    static if (is(T == JSONValue))
    {
        return v;
    }
    else static if (isNullable!T)
    {
        alias U = typeof(T.init.get());
        T r;
        if (v.type != JSONType.null_)
            r = T(fromJson!U(v));
        return r;
    }
    else static if (is(T == Snowflake))
    {
        switch (v.type)
        {
        case JSONType.string:
            return Snowflake.parse(v.str);
        case JSONType.integer:
            return Snowflake(cast(ulong) v.integer);
        case JSONType.uinteger:
            return Snowflake(v.uinteger);
        default:
            return Snowflake.none;
        }
    }
    else static if (is(T == bool))
    {
        return v.type == JSONType.true_;
    }
    else static if (is(T == enum))
    {
        return cast(T) fromJson!(OriginalType!T)(v);
    }
    else static if (isIntegral!T)
    {
        switch (v.type)
        {
        case JSONType.integer:
            return cast(T) v.integer;
        case JSONType.uinteger:
            return cast(T) v.uinteger;
        case JSONType.float_:
            return cast(T) v.floating;
        case JSONType.string:
            try
                return v.str.to!T;
            catch (ConvException)
                return T.init;
        default:
            return T.init;
        }
    }
    else static if (isFloatingPoint!T)
    {
        switch (v.type)
        {
        case JSONType.integer:
            return cast(T) v.integer;
        case JSONType.uinteger:
            return cast(T) v.uinteger;
        case JSONType.float_:
            return cast(T) v.floating;
        default:
            return T.init;
        }
    }
    else static if (isSomeString!T)
    {
        return v.type == JSONType.string ? v.str.to!T : T.init;
    }
    else static if (isArray!T)
    {
        alias E = ForeachType!T;
        T r;
        if (v.type == JSONType.array)
        {
            r.reserve(v.array.length);
            foreach (e; v.array)
                r ~= fromJson!E(e);
        }
        return r;
    }
    else static if (is(T == struct))
    {
        T r;
        if (v.type != JSONType.object)
            return r;
        static foreach (name; FieldNameTuple!T)
        {
            static if (!hasUDA!(__traits(getMember, T, name), JsonIgnore))
            {
                {
                    enum key = jsonKey!(T, name);
                    if (auto p = key in v.object)
                    {
                        if (p.type != JSONType.null_)
                            __traits(getMember, r, name) = fromJson!(typeof(__traits(getMember, r, name)))(*p);
                    }
                }
            }
        }
        return r;
    }
    else
        static assert(false, "zcord.json: cannot deserialise " ~ T.stringof);
}

private bool isDefaultValue(T)(auto ref const T v)
{
    static if (isNullable!T)
        return v.isNull;
    else static if (is(T == JSONValue))
        return v.type == JSONType.null_;
    else static if (isArray!T)
        return v.length == 0;
    else static if (isFloatingPoint!T)
        return v == 0;
    else
        return v == T.init;
}

/// Convert a `T` to JSON. Fields equal to their default are skipped unless
/// marked `@JsonAlways`.
JSONValue toJson(T)(auto ref const T value)
{
    static if (is(T == JSONValue))
    {
        return cast(JSONValue) value;
    }
    else static if (isNullable!T)
    {
        if (value.isNull)
            return JSONValue(null);
        return toJson(value.get);
    }
    else static if (is(T == Snowflake))
    {
        return JSONValue(value.toString);
    }
    else static if (is(T == bool))
    {
        return JSONValue(value);
    }
    else static if (is(T == enum))
    {
        return toJson(cast(OriginalType!T) value);
    }
    else static if (isIntegral!T)
    {
        static if (isSigned!T)
            return JSONValue(cast(long) value);
        else
            return JSONValue(cast(ulong) value);
    }
    else static if (isFloatingPoint!T)
    {
        return JSONValue(cast(double) value);
    }
    else static if (isSomeString!T)
    {
        return JSONValue(value.to!string);
    }
    else static if (isArray!T)
    {
        JSONValue[] items;
        items.reserve(value.length);
        foreach (e; value)
            items ~= toJson(e);
        return JSONValue(items);
    }
    else static if (is(T == struct))
    {
        JSONValue obj = parseJSON("{}");
        static foreach (name; FieldNameTuple!T)
        {
            static if (!hasUDA!(__traits(getMember, T, name), JsonIgnore))
            {
                {
                    enum key = jsonKey!(T, name);
                    alias F = typeof(__traits(getMember, value, name));
                    static if (hasUDA!(__traits(getMember, T, name), JsonAlways))
                        enum always = true;
                    else
                        enum always = false;
                    if (always || !isDefaultValue!F(__traits(getMember, value, name)))
                        obj[key] = toJson(__traits(getMember, value, name));
                }
            }
        }
        return obj;
    }
    else
        static assert(false, "zcord.json: cannot serialise " ~ T.stringof);
}

/// An empty JSON object.
JSONValue emptyObject()
{
    return parseJSON("{}");
}

/// Safe member access: `null` JSON when `v` is not an object or lacks the key.
JSONValue member(JSONValue v, string key)
{
    if (v.type == JSONType.object)
        if (auto p = key in v.object)
            return *p;
    return JSONValue(null);
}

/// Typed member access with a fallback.
T get(T)(JSONValue v, string key, T fallback = T.init)
{
    auto m = member(v, key);
    if (m.type == JSONType.null_)
        return fallback;
    return fromJson!T(m);
}

version (unittest)
{
    private struct Inner
    {
        string theName;
        int count;
    }

    private struct Sample
    {
        Snowflake id;
        string globalName;
        bool isBot;
        Inner[] things;
        Nullable!uint color;
        string type_;
        @JsonName("odd-key") int odd;
        @JsonAlways string[] parse;
        @JsonIgnore int secret;
        ulong perms;
    }
}

unittest
{
    auto j = parseJSON(`{"id":"123456789012345678","global_name":"Zed","is_bot":true,
        "things":[{"the_name":"a","count":3},{"the_name":"b"}],"color":0,
        "type":"x","odd-key":7,"secret":9,"perms":"8"}`);
    auto s = fromJson!Sample(j);
    assert(s.id.value == 123456789012345678UL);
    assert(s.globalName == "Zed");
    assert(s.isBot);
    assert(s.things.length == 2 && s.things[0].theName == "a" && s.things[0].count == 3);
    assert(!s.color.isNull && s.color.get == 0);
    assert(s.type_ == "x");
    assert(s.odd == 7);
    assert(s.secret == 0); // ignored
    assert(s.perms == 8); // numeric string accepted

    auto out_ = toJson(s);
    assert(out_["id"].str == "123456789012345678");
    assert(out_["global_name"].str == "Zed");
    assert(out_["color"].uinteger == 0); // Nullable keeps an explicit 0
    assert("parse" in out_.object); // @JsonAlways, even though empty
    assert("secret" !in out_.object);
    assert(out_["odd-key"].integer == 7);
    assert(out_["things"].array.length == 2);
    assert("count" !in out_["things"][1].object); // default skipped
}
