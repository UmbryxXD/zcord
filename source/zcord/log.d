/// Tiny logger shared by the gateway and client.
module zcord.log;

import std.stdio : stderr;

enum LogLevel
{
    debug_,
    info,
    warn,
    error,
    off,
}

/// Writes timestamped lines to stderr unless a `sink` is installed.
class Logger
{
    LogLevel level = LogLevel.info;
    /// Replace to route logs elsewhere.
    void delegate(LogLevel, string) sink;

    void log(LogLevel l, lazy string msg)
    {
        if (l < level || level == LogLevel.off)
            return;
        string text;
        try
            text = msg();
        catch (Exception e)
            text = "(log message failed: " ~ e.msg ~ ")";
        if (sink !is null)
        {
            sink(l, text);
            return;
        }
        import std.datetime : Clock;
        import std.format : format;

        auto t = Clock.currTime;
        static immutable names = ["DEBUG", "INFO ", "WARN ", "ERROR"];
        try
            stderr.writefln("%02d:%02d:%02d [zcord %s] %s", t.hour, t.minute, t.second, names[l], text);
        catch (Exception)
        {
        }
    }

    void debug_(lazy string m)
    {
        log(LogLevel.debug_, m);
    }

    void info(lazy string m)
    {
        log(LogLevel.info, m);
    }

    void warn(lazy string m)
    {
        log(LogLevel.warn, m);
    }

    void error(lazy string m)
    {
        log(LogLevel.error, m);
    }
}
