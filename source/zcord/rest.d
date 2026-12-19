/// Low level HTTP client with Discord rate limit handling.
module zcord.rest;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, Duration, msecs, seconds;
import std.algorithm : min, max;
import std.array : appender, split;
import std.ascii : isDigit;
import std.conv : to;
import std.json;
import std.net.curl : HTTP, CurlException;
import std.string : toLower, strip, indexOf;
import std.uri : encodeComponent;
import zcord.errors;
import zcord.models : FileUpload;

/// Library version, sent in the User-Agent.
enum zcordVersion = "0.1.0";

/// Collapse a request path into a rate limit key. Only channel, guild and
/// webhook IDs are "major parameters" that get their own bucket.
string routeKey(string method, string path) pure @safe
{
    string[] parts;
    string prev;
    foreach (seg; path.split('/'))
    {
        if (!seg.length)
            continue;
        bool numeric = true;
        foreach (c; seg)
            if (!isDigit(c))
            {
                numeric = false;
                break;
            }
        if (numeric)
        {
            if (prev == "channels" || prev == "guilds" || prev == "webhooks")
                parts ~= seg;
            else
                parts ~= ":id";
        }
        else if (seg.length > 40)
            parts ~= ":token";
        else
            parts ~= seg;
        prev = seg;
    }
    string r = method;
    foreach (p; parts)
        r ~= "/" ~ p;
    return r;
}

@safe pure unittest
{
    assert(routeKey("GET", "/channels/123/messages/456") == "GET/channels/123/messages/:id");
    assert(routeKey("POST", "/guilds/9/bans/77") == "POST/guilds/9/bans/:id");
    assert(routeKey("GET", "/users/@me") == "GET/users/@me");
    assert(routeKey("POST", "/webhooks/5/" ~ "x".repeatStr(60)) == "POST/webhooks/5/:token");
}

version (unittest)
{
    private string repeatStr(string s, size_t n) pure @safe
    {
        string r;
        foreach (i; 0 .. n)
            r ~= s;
        return r;
    }
}

/// The result of one HTTP exchange.
struct RestResponse
{
    int status;
    string body_;
    string[string] headers; /// keys lower-cased
}

/// Pluggable transport, so tests can run without a network.
alias Transport = RestResponse delegate(string method, string url, string[string] headers,
        const(ubyte)[] body_, bool hasBody);

private long nowMs() @trusted nothrow
{
    static MonoTime epoch;
    static bool init;
    if (!init)
    {
        epoch = MonoTime.currTime;
        init = true;
    }
    return (MonoTime.currTime - epoch).total!"msecs";
}

/// Sends requests to the Discord REST API, obeying rate limits.
class RestClient
{
    string token;
    string baseUrl = "https://discord.com/api/v10";
    string userAgent = "DiscordBot (https://github.com/zenvyx/zcord, " ~ zcordVersion ~ ") D";
    /// How many times to retry on 429 or 5xx before giving up.
    int maxRetries = 5;
    Duration timeout = 30.seconds;
    Duration connectTimeout = 10.seconds;
    /// Replace the real HTTP layer (used by tests).
    Transport transport;

    private struct Bucket
    {
        int remaining = 1;
        long resetAt;
    }

    private Bucket[string] buckets;
    private long globalUntil;
    private Mutex mtx;

    this(string token)
    {
        this.token = token;
        mtx = new Mutex;
    }

    /// Call a JSON endpoint. `body_` is sent when `hasBody` is true.
    JSONValue request(string method, string path, JSONValue body_ = JSONValue.init,
            bool hasBody = false, string[string] query = null, string auditReason = "",
            bool authorize = true)
    {
        ubyte[] payload;
        string ct;
        if (hasBody)
        {
            payload = cast(ubyte[]) body_.toString.dup;
            ct = "application/json";
        }
        return send(method, path, payload, hasBody, ct, query, auditReason, authorize);
    }

    /// POST/PATCH a message with files attached (multipart/form-data).
    JSONValue requestMultipart(string method, string path, JSONValue payloadJson,
            const(FileUpload)[] files, string auditReason = "")
    {
        import std.format : format;
        import std.random : uniform;

        immutable boundary = "zcord" ~ uniform(0UL, ulong.max).to!string(16);
        auto buf = appender!(ubyte[]);

        void text(string s)
        {
            buf.put(cast(const(ubyte)[]) s);
        }

        // Describe attachments so Discord links filenames to file parts.
        JSONValue[] atts;
        foreach (i, f; files)
        {
            JSONValue a = parseJSON("{}");
            a["id"] = cast(long) i;
            a["filename"] = f.filename;
            atts ~= a;
        }
        payloadJson["attachments"] = JSONValue(atts);

        text("--" ~ boundary ~ "\r\n");
        text("Content-Disposition: form-data; name=\"payload_json\"\r\n");
        text("Content-Type: application/json\r\n\r\n");
        text(payloadJson.toString);
        text("\r\n");
        foreach (i, f; files)
        {
            text("--" ~ boundary ~ "\r\n");
            text(format("Content-Disposition: form-data; name=\"files[%d]\"; filename=\"%s\"\r\n",
                    i, sanitizeHeaderValue(f.filename)));
            text("Content-Type: " ~ sanitizeHeaderValue(f.contentType) ~ "\r\n\r\n");
            buf.put(f.data);
            text("\r\n");
        }
        text("--" ~ boundary ~ "--\r\n");

        return send(method, path, buf.data, true, "multipart/form-data; boundary=" ~ boundary,
                null, auditReason, true);
    }

    private JSONValue send(string method, string path, const(ubyte)[] payload, bool hasBody,
            string contentType, string[string] query, string auditReason, bool authorize)
    {
        string url = baseUrl ~ path;
        if (query.length)
        {
            string[] kv;
            foreach (k, v; query)
                kv ~= encodeComponent(k) ~ "=" ~ encodeComponent(v);
            import std.algorithm : sort;
            import std.array : join;

            sort(kv);
            url ~= "?" ~ kv.join("&");
        }

        string[string] headers;
        headers["User-Agent"] = userAgent;
        if (authorize)
            headers["Authorization"] = "Bot " ~ token;
        if (hasBody)
            headers["Content-Type"] = contentType;
        if (auditReason.length)
            headers["X-Audit-Log-Reason"] = encodeComponent(auditReason);

        immutable key = routeKey(method, path);
        int attempt = 0;
        while (true)
        {
            acquire(key);
            RestResponse r;
            try
            {
                r = transport !is null ? transport(method, url, headers, payload, hasBody)
                    : curlRequest(method, url, headers, payload, hasBody);
            }
            catch (CurlException e)
            {
                if (++attempt > maxRetries)
                    throw new ConnectionException("REST request failed: " ~ e.msg);
                Thread.sleep(backoff(attempt));
                continue;
            }

            update(key, r);

            if (r.status == 429)
            {
                double retry = 1.0;
                bool global = false;
                try
                {
                    auto j = parseJSON(r.body_);
                    if (auto p = "retry_after" in j.object)
                        retry = p.type == JSONType.float_ ? p.floating : cast(double) p.integer;
                    if (auto p = "global" in j.object)
                        global = p.type == JSONType.true_;
                }
                catch (Exception)
                {
                }
                if (++attempt > maxRetries)
                    throw new RateLimitException(retry, global, r.body_);
                lockedSet(key, global, retry);
                continue; // acquire() will now sleep as long as needed
            }

            if (r.status >= 500 && r.status < 600)
            {
                if (++attempt > maxRetries)
                    throw errorFor(r);
                Thread.sleep(backoff(attempt));
                continue;
            }

            if (r.status < 200 || r.status >= 300)
                throw errorFor(r);

            if (!r.body_.strip.length)
                return JSONValue(null);
            try
                return parseJSON(r.body_);
            catch (JSONException e)
                throw new DiscordException("Discord returned invalid JSON: " ~ e.msg);
        }
    }

    private static Duration backoff(int attempt) @safe nothrow
    {
        return msecs(min(250L << min(attempt, 5), 8000L));
    }

    private static HttpException errorFor(RestResponse r)
    {
        int code = 0;
        string msg = r.body_.length > 200 ? r.body_[0 .. 200] : r.body_;
        try
        {
            auto j = parseJSON(r.body_);
            if (auto c = "code" in j.object)
                code = cast(int) c.integer;
            if (auto m = "message" in j.object)
                msg = m.str;
        }
        catch (Exception)
        {
        }
        return new HttpException(r.status, code, msg, r.body_);
    }

    /// Block until we may send on `key`.
    private void acquire(string key)
    {
        while (true)
        {
            long wait = 0;
            synchronized (mtx)
            {
                immutable now = nowMs();
                wait = max(0L, globalUntil - now);
                if (auto b = key in buckets)
                {
                    if (b.remaining <= 0 && b.resetAt > now)
                        wait = max(wait, b.resetAt - now);
                    else if (wait == 0)
                    {
                        if (b.remaining > 0)
                            b.remaining--;
                        return;
                    }
                }
                else if (wait == 0)
                {
                    buckets[key] = Bucket(0, 0); // first use: reserve, real numbers arrive with the response
                    return;
                }
            }
            Thread.sleep(msecs(wait + 5));
        }
    }

    private void update(string key, RestResponse r)
    {
        synchronized (mtx)
        {
            auto b = key in buckets;
            if (b is null)
            {
                buckets[key] = Bucket(1, 0);
                b = key in buckets;
            }
            if (auto rem = "x-ratelimit-remaining" in r.headers)
            {
                try
                    b.remaining = (*rem).to!int;
                catch (Exception)
                {
                }
                if (auto ra = "x-ratelimit-reset-after" in r.headers)
                {
                    try
                        b.resetAt = nowMs() + cast(long)((*ra).to!double * 1000.0) + 1;
                    catch (Exception)
                    {
                    }
                }
            }
            else if (r.status != 429)
            {
                // No header: assume unlimited, undo our reservation.
                b.remaining = max(b.remaining, 1);
            }
        }
    }

    private void lockedSet(string key, bool global, double retryAfter)
    {
        synchronized (mtx)
        {
            immutable until = nowMs() + cast(long)(retryAfter * 1000.0) + 1;
            if (global)
                globalUntil = max(globalUntil, until);
            else
            {
                auto b = key in buckets;
                if (b is null)
                {
                    buckets[key] = Bucket(0, until);
                }
                else
                {
                    b.remaining = 0;
                    b.resetAt = until;
                }
            }
        }
    }

    private RestResponse curlRequest(string method, string url, string[string] headers,
            const(ubyte)[] payload, bool hasBody)
    {
        auto http = HTTP(url);
        http.operationTimeout = timeout;
        http.connectTimeout = connectTimeout;
        http.dnsTimeout = connectTimeout;

        switch (method)
        {
        case "GET":
            http.method = HTTP.Method.get;
            break;
        case "POST":
            http.method = HTTP.Method.post;
            break;
        case "PUT":
            http.method = HTTP.Method.put;
            break;
        case "PATCH":
            http.method = HTTP.Method.patch;
            break;
        case "DELETE":
            http.method = HTTP.Method.del;
            break;
        default:
            throw new DiscordException("unsupported HTTP method " ~ method);
        }

        foreach (k, v; headers)
            http.addRequestHeader(k, v);

        immutable needsBody = method == "POST" || method == "PUT" || method == "PATCH";
        if (needsBody)
        {
            http.contentLength = payload.length;
            size_t off;
            http.onSend = (void[] buf) {
                immutable n = min(buf.length, payload.length - off);
                (cast(ubyte[]) buf)[0 .. n] = payload[off .. off + n];
                off += n;
                return n;
            };
        }

        RestResponse resp;
        auto bodyBuf = appender!(ubyte[]);
        http.onReceive = (ubyte[] d) { bodyBuf.put(d); return d.length; };
        http.onReceiveStatusLine = (HTTP.StatusLine s) { resp.status = s.code; };
        http.onReceiveHeader = (in char[] k, in char[] v) {
            resp.headers[k.idup.toLower] = v.idup.strip;
        };
        http.perform();
        resp.body_ = cast(string) bodyBuf.data.idup;
        return resp;
    }
}

/// Strip characters that could break out of a multipart header.
string sanitizeHeaderValue(string s) pure @safe
{
    string r;
    foreach (c; s)
        if (c != '"' && c != '\r' && c != '\n' && c != '\\')
            r ~= c;
    return r;
}

@safe pure unittest
{
    assert(sanitizeHeaderValue("a\"b\r\nc.png") == "abc.png");
}

// A scripted transport lets us exercise retry and rate limit logic offline.
unittest
{
    auto c = new RestClient("tok");
    int calls;
    c.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        calls++;
        assert(h["Authorization"] == "Bot tok");
        if (calls == 1)
            return RestResponse(429, `{"retry_after":0.05,"global":false}`, null);
        if (calls == 2)
            return RestResponse(503, "oops", null);
        return RestResponse(200, `{"ok":true}`, ["x-ratelimit-remaining": "4", "x-ratelimit-reset-after": "0.1"]);
    };
    auto t0 = MonoTime.currTime;
    auto j = c.request("GET", "/users/@me");
    assert(j["ok"].type == JSONType.true_);
    assert(calls == 3);
    assert((MonoTime.currTime - t0) >= msecs(45)); // honoured retry_after
}

unittest
{
    auto c = new RestClient("tok");
    c.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        return RestResponse(403, `{"message":"Missing Permissions","code":50013}`, null);
    };
    try
    {
        c.request("DELETE", "/channels/1/messages/2");
        assert(false, "should have thrown");
    }
    catch (HttpException e)
    {
        assert(e.status == 403 && e.code == 50013 && e.isForbidden);
    }
}

unittest
{
    // Bucket exhaustion makes the next call on that route wait for the reset.
    auto c = new RestClient("tok");
    int calls;
    c.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        calls++;
        return RestResponse(200, "{}", ["x-ratelimit-remaining": "0", "x-ratelimit-reset-after": "0.15"]);
    };
    c.request("GET", "/channels/1/messages");
    auto t0 = MonoTime.currTime;
    c.request("GET", "/channels/1/messages");
    assert((MonoTime.currTime - t0) >= msecs(120));
    // A different channel is a different bucket and must not wait.
    t0 = MonoTime.currTime;
    c.request("GET", "/channels/2/messages");
    assert((MonoTime.currTime - t0) < msecs(100));
    assert(calls == 3);
}

unittest
{
    // Query strings are sorted and URL-encoded; empty bodies parse to null.
    auto c = new RestClient("tok");
    string seen;
    c.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        seen = url;
        return RestResponse(204, "", null);
    };
    auto j = c.request("GET", "/x", JSONValue.init, false, ["b": "2 3", "a": "1"]);
    import std.algorithm : endsWith;
    assert(seen.endsWith("/x?a=1&b=2%203"));
    assert(j.type == JSONType.null_);
}
