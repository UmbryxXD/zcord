/// Discord snowflake IDs.
module zcord.snowflake;

import std.conv : to, ConvException;
import std.datetime : SysTime, UTC, unixTimeToStdTime, dur;

/// A 64-bit Discord ID. `Snowflake.none` (0) means "not set".
struct Snowflake
{
    /// Milliseconds between the Unix epoch and the first second of 2015 (Discord epoch).
    enum ulong discordEpoch = 1_420_070_400_000UL;

    ulong value;

    this(ulong v) pure nothrow @nogc @safe
    {
        value = v;
    }

    this(string s) pure @safe
    {
        value = s.to!ulong;
    }

    /// The "unset" snowflake.
    static Snowflake none() pure nothrow @nogc @safe
    {
        return Snowflake(0UL);
    }

    /// Parse a decimal string; returns `none` when it is not a valid ID.
    static Snowflake parse(string s) pure @safe nothrow
    {
        try
            return Snowflake(s.to!ulong);
        catch (Exception)
            return none;
    }

    @property bool isNone() const pure nothrow @nogc @safe
    {
        return value == 0;
    }

    string toString() const pure @safe
    {
        return value.to!string;
    }

    /// Unix timestamp (milliseconds) encoded in the ID.
    @property ulong unixMillis() const pure nothrow @nogc @safe
    {
        return (value >> 22) + discordEpoch;
    }

    /// When this object was created.
    @property SysTime createdAt() const @safe
    {
        immutable ms = unixMillis;
        return SysTime(unixTimeToStdTime(cast(long)(ms / 1000)), UTC()) + dur!"msecs"(cast(long)(ms % 1000));
    }

    @property ubyte workerId() const pure nothrow @nogc @safe
    {
        return cast(ubyte)((value >> 17) & 0x1F);
    }

    @property ubyte processId() const pure nothrow @nogc @safe
    {
        return cast(ubyte)((value >> 12) & 0x1F);
    }

    @property ushort increment() const pure nothrow @nogc @safe
    {
        return cast(ushort)(value & 0xFFF);
    }

    int opCmp(const Snowflake other) const pure nothrow @nogc @safe
    {
        return value < other.value ? -1 : (value > other.value ? 1 : 0);
    }
}

@safe unittest
{
    // The example snowflake from the Discord documentation.
    auto s = Snowflake("175928847299117063");
    assert(s.unixMillis == 1_462_015_105_796UL);
    assert(s.workerId == 1);
    assert(s.processId == 0);
    assert(s.increment == 7);
    assert(s.toString == "175928847299117063");
    assert(s.createdAt.year == 2016);
    assert(Snowflake.parse("nope").isNone);
    assert(Snowflake.none < s);
}
