/// RFC 6455 WebSocket client (text/binary/ping/pong/close, fragmentation).
module zcord.websocket;

import core.sync.mutex : Mutex;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : min, canFind, startsWith;
import std.array : appender;
import std.base64 : Base64;
import std.conv : to, ConvException;
import std.digest.sha : sha1Of;
import std.random : Random, unpredictableSeed, uniform;
import std.string : indexOf, toLower, strip, split, splitLines;
import std.utf : validate, UTFException;
import zcord.errors;
import zcord.tls;

/// Result of reading from a WebSocket.
struct WsMessage
{
    enum Kind
    {
        text,
        binary,
        close
    }

    Kind kind;
    string text; /// for `text`
    ubyte[] data; /// for `binary`
    ushort closeCode; /// for `close`
    string closeReason; /// for `close`
}

/// Parsed ws:// or wss:// URL.
struct WsUrl
{
    bool secure;
    string host;
    ushort port;
    string path; /// includes the query string, always starts with '/'
}

WsUrl parseWsUrl(string url) @safe
{
    WsUrl u;
    string rest;
    if (url.startsWith("wss://"))
    {
        u.secure = true;
        rest = url[6 .. $];
    }
    else if (url.startsWith("ws://"))
    {
        rest = url[5 .. $];
    }
    else
        throw new ConnectionException("not a ws:// or wss:// URL: " ~ url);

    import std.algorithm : countUntil;

    immutable cut = rest.countUntil!(c => c == '/' || c == '?');
    string hostport = cut < 0 ? rest : rest[0 .. cut];
    u.path = cut < 0 ? "/" : rest[cut .. $];
    if (u.path[0] == '?')
        u.path = "/" ~ u.path;

    u.port = u.secure ? 443 : 80;
    auto colon = hostport.indexOf(':');
    if (hostport.startsWith("["))
    {
        // IPv6 literal
        auto close = hostport.indexOf(']');
        if (close < 0)
            throw new ConnectionException("bad IPv6 host in " ~ url);
        u.host = hostport[1 .. close];
        if (close + 1 < hostport.length && hostport[close + 1] == ':')
            u.port = parsePort(hostport[close + 2 .. $]);
    }
    else if (colon >= 0)
    {
        u.host = hostport[0 .. colon];
        u.port = parsePort(hostport[colon + 1 .. $]);
    }
    else
        u.host = hostport;
    if (!u.host.length)
        throw new ConnectionException("missing host in " ~ url);
    return u;
}

private ushort parsePort(string s) @safe
{
    try
        return s.to!ushort;
    catch (ConvException)
        throw new ConnectionException("bad port: " ~ s);
}

@safe unittest
{
    auto u = parseWsUrl("wss://gateway.discord.gg/?v=10&encoding=json");
    assert(u.secure && u.host == "gateway.discord.gg" && u.port == 443 && u.path == "/?v=10&encoding=json");
    u = parseWsUrl("ws://127.0.0.1:8765");
    assert(!u.secure && u.host == "127.0.0.1" && u.port == 8765 && u.path == "/");
    u = parseWsUrl("wss://h.example:9443/a/b");
    assert(u.port == 9443 && u.path == "/a/b");
    u = parseWsUrl("ws://[::1]:99/x");
    assert(u.host == "::1" && u.port == 99);
    u = parseWsUrl("wss://h?x=1");
    assert(u.path == "/?x=1");
}

// ------------------------------------------------------------ frame codec

enum Opcode : ubyte
{
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
}

struct Frame
{
    bool fin;
    ubyte opcode;
    ubyte[] payload;
}

/// Build one frame. Pass a `maskKey` for client->server frames.
ubyte[] encodeFrame(ubyte opcode, const(ubyte)[] payload, bool fin = true, const(ubyte)[4]* maskKey = null) pure @safe
{
    auto b = appender!(ubyte[]);
    b.put(cast(ubyte)((fin ? 0x80 : 0) | (opcode & 0x0F)));
    immutable maskBit = maskKey !is null ? 0x80 : 0;
    if (payload.length < 126)
        b.put(cast(ubyte)(maskBit | payload.length));
    else if (payload.length <= 0xFFFF)
    {
        b.put(cast(ubyte)(maskBit | 126));
        b.put(cast(ubyte)(payload.length >> 8));
        b.put(cast(ubyte)(payload.length & 0xFF));
    }
    else
    {
        b.put(cast(ubyte)(maskBit | 127));
        foreach_reverse (i; 0 .. 8)
            b.put(cast(ubyte)((cast(ulong) payload.length >> (8 * i)) & 0xFF));
    }
    if (maskKey !is null)
    {
        b.put((*maskKey)[]);
        foreach (i, c; payload)
            b.put(cast(ubyte)(c ^ (*maskKey)[i & 3]));
    }
    else
        b.put(payload);
    return b.data;
}

/// Try to take one complete frame off the front of `buf`. Returns false if more bytes are needed.
bool tryParseFrame(ref ubyte[] buf, out Frame f, size_t maxPayload) @safe
{
    if (buf.length < 2)
        return false;
    immutable b0 = buf[0], b1 = buf[1];
    if (b0 & 0x70)
        throw new ConnectionException("WebSocket protocol error: reserved bits set");
    immutable masked = (b1 & 0x80) != 0;
    ulong len = b1 & 0x7F;
    size_t pos = 2;
    if (len == 126)
    {
        if (buf.length < 4)
            return false;
        len = (cast(ulong) buf[2] << 8) | buf[3];
        pos = 4;
    }
    else if (len == 127)
    {
        if (buf.length < 10)
            return false;
        len = 0;
        foreach (i; 0 .. 8)
            len = (len << 8) | buf[2 + i];
        pos = 10;
    }
    if (len > maxPayload)
        throw new ConnectionException("WebSocket message too large (" ~ len.to!string ~ " bytes)");
    ubyte[4] key;
    if (masked)
    {
        if (buf.length < pos + 4)
            return false;
        key[] = buf[pos .. pos + 4];
        pos += 4;
    }
    if (buf.length < pos + len)
        return false;

    f.fin = (b0 & 0x80) != 0;
    f.opcode = b0 & 0x0F;
    f.payload = buf[pos .. pos + cast(size_t) len].dup;
    if (masked)
        foreach (i, ref c; f.payload)
            c ^= key[i & 3];
    buf = buf[pos + cast(size_t) len .. $];
    return true;
}

unittest
{
    // Round trip for each length class, masked and unmasked.
    foreach (n; [0, 5, 125, 126, 300, 65535, 65536, 70000])
    {
        auto payload = new ubyte[](n);
        foreach (i, ref c; payload)
            c = cast(ubyte)(i * 7);
        ubyte[4] key = [0x12, 0x34, 0x56, 0x78];
        foreach (useMask; [false, true])
        {
            auto wire = useMask ? encodeFrame(Opcode.binary, payload, true, &key) : encodeFrame(Opcode.binary, payload);
            Frame f;
            auto buf = wire.dup;
            // Feed it a byte short first: must ask for more.
            auto partial = wire[0 .. $ - 1].dup;
            if (wire.length > 1)
                assert(!tryParseFrame(partial, f, 1 << 20));
            assert(tryParseFrame(buf, f, 1 << 20));
            assert(f.fin && f.opcode == Opcode.binary && f.payload == payload);
            assert(buf.length == 0);
        }
    }
}

@safe unittest
{
    // Two frames back to back, plus an oversize rejection.
    auto a = encodeFrame(Opcode.text, cast(const(ubyte)[]) "hi", false);
    auto b = encodeFrame(Opcode.continuation, cast(const(ubyte)[]) "!", true);
    auto buf = a ~ b;
    Frame f;
    assert(tryParseFrame(buf, f, 100) && !f.fin && f.opcode == Opcode.text);
    assert(tryParseFrame(buf, f, 100) && f.fin && f.opcode == Opcode.continuation);
    assert(buf.length == 0);

    auto big = encodeFrame(Opcode.binary, new ubyte[](200));
    bool threw;
    try
        tryParseFrame(big, f, 100);
    catch (ConnectionException)
        threw = true;
    assert(threw);
}

/// RFC 6455 section 1.3.
string acceptKey(string key) @safe
{
    return Base64.encode(sha1Of(key ~ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"));
}

@safe unittest
{
    // The worked example from the RFC.
    assert(acceptKey("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
}

// ------------------------------------------------------------------ client

/// A blocking WebSocket client. One thread reads; any thread may send.
class WebSocket
{
    /// Biggest message we accept.
    size_t maxMessageSize = 32 * 1024 * 1024;
    /// Extra trusted CA bundle for wss:// (system roots are always trusted).
    string caFile;
    /// Extra headers for the upgrade request.
    string[string] headers;

    private Stream stream;
    private ubyte[] rbuf;
    private Mutex writeMtx;
    private Random rng;
    private bool sentClose;
    private bool closed;
    private ubyte fragOpcode;
    private ubyte[] fragData;

    this()
    {
        writeMtx = new Mutex;
        rng = Random(unpredictableSeed);
    }

    @property bool isOpen() const pure nothrow @nogc @safe
    {
        return stream !is null && !closed;
    }

    /// Connect and perform the HTTP upgrade.
    void connect(string url, Duration timeout = 15.seconds)
    {
        auto u = parseWsUrl(url);
        auto sock = tcpConnect(u.host, u.port, timeout);
        try
        {
            stream = u.secure ? cast(Stream) new TlsStream(sock, u.host, caFile) : cast(Stream) new PlainStream(sock);
        }
        catch (Exception e)
        {
            sock.close();
            throw e;
        }
        closed = false;
        sentClose = false;
        rbuf = null;
        fragData = null;
        fragOpcode = 0;

        try
            handshake(u, timeout);
        catch (Exception e)
        {
            stream.abort();
            stream.close();
            stream = null;
            throw e;
        }
    }

    private void handshake(WsUrl u, Duration timeout)
    {
        ubyte[16] raw;
        foreach (ref c; raw)
            c = cast(ubyte) uniform(0, 256, rng);
        immutable key = Base64.encode(raw[]);

        string hostHeader = u.host.canFind(':') ? "[" ~ u.host ~ "]" : u.host;
        if ((u.secure && u.port != 443) || (!u.secure && u.port != 80))
            hostHeader ~= ":" ~ u.port.to!string;

        string req = "GET " ~ u.path ~ " HTTP/1.1\r\n" ~ "Host: " ~ hostHeader ~ "\r\n"
            ~ "Upgrade: websocket\r\nConnection: Upgrade\r\n" ~ "Sec-WebSocket-Key: " ~ key
            ~ "\r\nSec-WebSocket-Version: 13\r\n";
        foreach (k, v; headers)
            req ~= k ~ ": " ~ v ~ "\r\n";
        req ~= "\r\n";
        stream.writeAll(cast(const(ubyte)[]) req);

        // Read until the blank line that ends the response headers.
        immutable deadline = MonoTime.currTime + timeout;
        ubyte[2048] tmp;
        ptrdiff_t end = -1;
        while (end < 0)
        {
            if (MonoTime.currTime > deadline)
                throw new ConnectionException("WebSocket handshake timed out");
            immutable n = stream.read(tmp[], 200.msecs);
            if (n < 0)
                throw new ConnectionException("server closed during WebSocket handshake");
            rbuf ~= tmp[0 .. n];
            end = indexOfHeaderEnd(rbuf);
            if (rbuf.length > 64 * 1024)
                throw new ConnectionException("WebSocket handshake response too large");
        }

        auto head = cast(string) rbuf[0 .. end].idup;
        rbuf = rbuf[end + 4 .. $];
        auto lines = head.splitLines;
        if (!lines.length || !lines[0].canFind(" 101"))
            throw new ConnectionException("WebSocket upgrade refused: " ~ (lines.length ? lines[0] : "empty response"));

        string accept;
        foreach (l; lines[1 .. $])
        {
            auto c = l.indexOf(':');
            if (c > 0 && l[0 .. c].strip.toLower == "sec-websocket-accept")
                accept = l[c + 1 .. $].strip;
        }
        if (accept != acceptKey(key))
            throw new ConnectionException("WebSocket handshake failed: bad Sec-WebSocket-Accept");
    }

    private static ptrdiff_t indexOfHeaderEnd(const(ubyte)[] b) pure nothrow @nogc @safe
    {
        if (b.length < 4)
            return -1;
        foreach (i; 0 .. b.length - 3)
            if (b[i] == '\r' && b[i + 1] == '\n' && b[i + 2] == '\r' && b[i + 3] == '\n')
                return i;
        return -1;
    }

    /// Wait up to `wait` for the next message. Returns false if none arrived.
    /// Ping frames are answered here; a close frame is returned as a `close` message.
    bool read(out WsMessage m, Duration wait)
    {
        if (stream is null)
            throw new ConnectionException("WebSocket is not connected");
        immutable deadline = MonoTime.currTime + wait;
        ubyte[16 * 1024] tmp;
        while (true)
        {
            Frame f;
            while (tryParseFrame(rbuf, f, maxMessageSize))
            {
                if (handleFrame(f, m))
                    return true;
            }
            if (closed)
                throw new ConnectionException("WebSocket closed");

            immutable left = deadline - MonoTime.currTime;
            if (left <= Duration.zero)
                return false;
            immutable n = stream.read(tmp[], min(left, 100.msecs));
            if (n < 0)
            {
                closed = true;
                throw new ConnectionException("connection closed by peer without a close frame");
            }
            if (n > 0)
                rbuf ~= tmp[0 .. n];
        }
    }

    private bool handleFrame(Frame f, out WsMessage m)
    {
        switch (f.opcode)
        {
        case Opcode.ping:
            sendFrame(Opcode.pong, f.payload);
            return false;
        case Opcode.pong:
            return false;
        case Opcode.close:
            m.kind = WsMessage.Kind.close;
            if (f.payload.length >= 2)
            {
                m.closeCode = cast(ushort)((f.payload[0] << 8) | f.payload[1]);
                m.closeReason = cast(string) f.payload[2 .. $].idup;
            }
            else
                m.closeCode = 1005; // "no status received"
            if (!sentClose)
            {
                try
                    sendClose(m.closeCode == 1005 ? 1000 : m.closeCode, "");
                catch (Exception)
                {
                }
            }
            closed = true;
            return true;
        case Opcode.text:
        case Opcode.binary:
            if (fragOpcode != 0)
                throw new ConnectionException("WebSocket protocol error: new message inside fragmented message");
            if (f.fin)
                return deliver(f.opcode, f.payload, m);
            fragOpcode = f.opcode;
            fragData = f.payload;
            return false;
        case Opcode.continuation:
            if (fragOpcode == 0)
                throw new ConnectionException("WebSocket protocol error: unexpected continuation frame");
            fragData ~= f.payload;
            if (fragData.length > maxMessageSize)
                throw new ConnectionException("WebSocket message too large");
            if (!f.fin)
                return false;
            auto op = fragOpcode;
            auto data = fragData;
            fragOpcode = 0;
            fragData = null;
            return deliver(op, data, m);
        default:
            throw new ConnectionException("WebSocket protocol error: unknown opcode " ~ f.opcode.to!string);
        }
    }

    private static bool deliver(ubyte opcode, ubyte[] data, out WsMessage m)
    {
        if (opcode == Opcode.text)
        {
            auto s = cast(string) data.idup;
            try
                validate(s);
            catch (UTFException)
                throw new ConnectionException("WebSocket protocol error: text message is not valid UTF-8");
            m.kind = WsMessage.Kind.text;
            m.text = s;
        }
        else
        {
            m.kind = WsMessage.Kind.binary;
            m.data = data;
        }
        return true;
    }

    private void sendFrame(ubyte opcode, const(ubyte)[] payload)
    {
        if (stream is null || closed && opcode != Opcode.close)
            throw new ConnectionException("WebSocket is not open");
        synchronized (writeMtx)
        {
            ubyte[4] key;
            foreach (ref c; key)
                c = cast(ubyte) uniform(0, 256, rng);
            stream.writeAll(encodeFrame(opcode, payload, true, &key));
        }
    }

    void sendText(string s)
    {
        sendFrame(Opcode.text, cast(const(ubyte)[]) s);
    }

    void sendBinary(const(ubyte)[] d)
    {
        sendFrame(Opcode.binary, d);
    }

    void sendClose(ushort code = 1000, string reason = "")
    {
        sentClose = true;
        ubyte[] p = [cast(ubyte)(code >> 8), cast(ubyte)(code & 0xFF)];
        p ~= cast(const(ubyte)[]) reason;
        sendFrame(Opcode.close, p);
    }

    /// Kill the connection immediately; unblocks a reader in another thread.
    void abort() nothrow
    {
        closed = true;
        if (stream !is null)
            stream.abort();
    }

    /// Release the socket. Call after the reader thread has stopped.
    void close() nothrow
    {
        closed = true;
        if (stream !is null)
        {
            stream.close();
            stream = null;
        }
    }
}
