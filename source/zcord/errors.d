/// Exception types thrown by zcord.
module zcord.errors;

/// Base class of everything zcord throws on purpose.
class DiscordException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

/// Discord answered with a non-2xx status.
class HttpException : DiscordException
{
    /// HTTP status code.
    int status;
    /// Discord's JSON error code (e.g. 50013 = Missing Permissions), or 0.
    int code;
    /// Raw response body.
    string body_;

    this(int status, int code, string message, string body_, string file = __FILE__, size_t line = __LINE__)
    {
        import std.conv : to;

        super("HTTP " ~ status.to!string ~ (code ? " (code " ~ code.to!string ~ ")" : "") ~ ": " ~ message, file, line);
        this.status = status;
        this.code = code;
        this.body_ = body_;
    }

    @property bool isNotFound() const pure nothrow @nogc @safe
    {
        return status == 404;
    }

    @property bool isForbidden() const pure nothrow @nogc @safe
    {
        return status == 403;
    }

    @property bool isUnauthorized() const pure nothrow @nogc @safe
    {
        return status == 401;
    }
}

/// We were rate limited and ran out of retries.
class RateLimitException : HttpException
{
    /// Seconds Discord told us to wait.
    double retryAfter;
    bool global;

    this(double retryAfter, bool global, string body_, string file = __FILE__, size_t line = __LINE__)
    {
        super(429, 0, "rate limited", body_, file, line);
        this.retryAfter = retryAfter;
        this.global = global;
    }
}

/// The socket, TLS or WebSocket layer failed.
class ConnectionException : DiscordException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

/// The gateway closed with a code we must not retry (bad token, bad intents, ...).
class GatewayFatalException : DiscordException
{
    int closeCode;

    this(int closeCode, string msg, string file = __FILE__, size_t line = __LINE__)
    {
        import std.conv : to;

        super("gateway closed with " ~ closeCode.to!string ~ ": " ~ msg, file, line);
        this.closeCode = closeCode;
    }
}
