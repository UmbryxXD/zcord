/// Byte streams used by the WebSocket client: plain TCP and TLS.
///
/// TLS uses the system OpenSSL (1.1 or 3.x), found with dlopen at run time,
/// so building zcord needs no OpenSSL headers or link flags.
module zcord.tls;

import core.sync.mutex : Mutex;
import core.time : Duration, msecs;
import std.socket;
import std.string : toStringz, fromStringz;
import zcord.errors;

/// Minimal blocking byte stream with a polling read.
interface Stream
{
    /// Wait up to `wait` for data. Returns bytes read (>0), 0 on timeout, -1 on clean EOF.
    ptrdiff_t read(ubyte[] buf, Duration wait);
    /// Write everything or throw.
    void writeAll(const(ubyte)[] data);
    /// Unblock any reader and make further I/O fail. Safe from any thread.
    void abort() nothrow;
    /// Release resources.
    void close() nothrow;
}

/// Plain TCP.
class PlainStream : Stream
{
    private Socket sock;
    private SocketSet set;
    private Mutex mtx;

    this(Socket s)
    {
        sock = s;
        set = new SocketSet(1);
        mtx = new Mutex;
    }

    ptrdiff_t read(ubyte[] buf, Duration wait)
    {
        set.reset();
        set.add(sock);
        immutable n = Socket.select(set, null, null, wait);
        if (n <= 0)
            return 0;
        immutable r = sock.receive(buf);
        if (r == 0)
            return -1;
        if (r == Socket.ERROR)
        {
            if (wouldHaveBlocked())
                return 0;
            throw new ConnectionException("socket read failed: " ~ lastSocketError());
        }
        return r;
    }

    void writeAll(const(ubyte)[] data)
    {
        synchronized (mtx)
        {
            while (data.length)
            {
                immutable r = sock.send(data);
                if (r == Socket.ERROR)
                {
                    if (wouldHaveBlocked())
                        continue;
                    throw new ConnectionException("socket write failed: " ~ lastSocketError());
                }
                if (r == 0)
                    throw new ConnectionException("socket closed during write");
                data = data[r .. $];
            }
        }
    }

    void abort() nothrow
    {
        try
            sock.shutdown(SocketShutdown.BOTH);
        catch (Exception)
        {
        }
    }

    void close() nothrow
    {
        try
            sock.close();
        catch (Exception)
        {
        }
    }
}

// ------------------------------------------------------------------ OpenSSL

private extern (C) nothrow @nogc
{
    alias t_OPENSSL_init_ssl = int function(ulong, const(void)*);
    alias t_TLS_client_method = const(void)* function();
    alias t_SSL_CTX_new = void* function(const(void)*);
    alias t_SSL_CTX_free = void function(void*);
    alias t_SSL_CTX_ctrl = long function(void*, int, long, void*);
    alias t_SSL_CTX_set_verify = void function(void*, int, void*);
    alias t_SSL_CTX_set_default_verify_paths = int function(void*);
    alias t_SSL_CTX_load_verify_locations = int function(void*, const(char)*, const(char)*);
    alias t_SSL_new = void* function(void*);
    alias t_SSL_free = void function(void*);
    alias t_SSL_set_fd = int function(void*, int);
    alias t_SSL_ctrl = long function(void*, int, long, void*);
    alias t_SSL_set1_host = int function(void*, const(char)*);
    alias t_SSL_connect = int function(void*);
    alias t_SSL_read = int function(void*, void*, int);
    alias t_SSL_write = int function(void*, const(void)*, int);
    alias t_SSL_pending = int function(const(void)*);
    alias t_SSL_shutdown = int function(void*);
    alias t_SSL_get_error = int function(const(void)*, int);
    alias t_SSL_get_verify_result = long function(const(void)*);
    alias t_ERR_get_error = ulong function();
    alias t_ERR_error_string_n = void function(ulong, char*, size_t);
}

private __gshared
{
    bool sslLoaded;
    t_OPENSSL_init_ssl p_OPENSSL_init_ssl;
    t_TLS_client_method p_TLS_client_method;
    t_SSL_CTX_new p_SSL_CTX_new;
    t_SSL_CTX_free p_SSL_CTX_free;
    t_SSL_CTX_ctrl p_SSL_CTX_ctrl;
    t_SSL_CTX_set_verify p_SSL_CTX_set_verify;
    t_SSL_CTX_set_default_verify_paths p_SSL_CTX_set_default_verify_paths;
    t_SSL_CTX_load_verify_locations p_SSL_CTX_load_verify_locations;
    t_SSL_new p_SSL_new;
    t_SSL_free p_SSL_free;
    t_SSL_set_fd p_SSL_set_fd;
    t_SSL_ctrl p_SSL_ctrl;
    t_SSL_set1_host p_SSL_set1_host;
    t_SSL_connect p_SSL_connect;
    t_SSL_read p_SSL_read;
    t_SSL_write p_SSL_write;
    t_SSL_pending p_SSL_pending;
    t_SSL_shutdown p_SSL_shutdown;
    t_SSL_get_error p_SSL_get_error;
    t_SSL_get_verify_result p_SSL_get_verify_result;
    t_ERR_get_error p_ERR_get_error;
    t_ERR_error_string_n p_ERR_error_string_n;
}

version (Posix)
{
    import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_NOW, RTLD_GLOBAL;

    private void* openLib(const(string)[] names) nothrow
    {
        foreach (n; names)
            if (auto h = dlopen(n.toStringz, RTLD_NOW | RTLD_GLOBAL))
                return h;
        return null;
    }

    private void* sym(void* lib, string name) nothrow
    {
        return dlsym(lib, name.toStringz);
    }
}
else version (Windows)
{
    // NOTE: the Windows branch has not been exercised by the zcord test suite.
    import core.sys.windows.winbase : LoadLibraryA, GetProcAddress;

    private void* openLib(const(string)[] names) nothrow
    {
        foreach (n; names)
            if (auto h = LoadLibraryA(n.toStringz))
                return h;
        return null;
    }

    private void* sym(void* lib, string name) nothrow
    {
        return cast(void*) GetProcAddress(lib, name.toStringz);
    }
}

/// A write to a peer-closed socket must give an error, never kill the process.
private void ignoreSigpipe() nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;

        signal(SIGPIPE, SIG_IGN);
    }
}

private void loadOpenSsl()
{
    synchronized
    {
        if (sslLoaded)
            return;
        ignoreSigpipe();

        version (Windows)
        {
            enum sslNames = ["libssl-3-x64.dll", "libssl-3.dll", "libssl-1_1-x64.dll", "libssl-1_1.dll"];
            enum cryptoNames = ["libcrypto-3-x64.dll", "libcrypto-3.dll", "libcrypto-1_1-x64.dll", "libcrypto-1_1.dll"];
        }
        else version (OSX)
        {
            enum sslNames = ["libssl.3.dylib", "libssl.1.1.dylib", "/opt/homebrew/lib/libssl.3.dylib",
                    "/usr/local/lib/libssl.3.dylib", "libssl.dylib"];
            enum cryptoNames = ["libcrypto.3.dylib", "libcrypto.1.1.dylib",
                    "/opt/homebrew/lib/libcrypto.3.dylib", "/usr/local/lib/libcrypto.3.dylib", "libcrypto.dylib"];
        }
        else
        {
            enum sslNames = ["libssl.so.3", "libssl.so.1.1", "libssl.so"];
            enum cryptoNames = ["libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so"];
        }

        auto ssl = openLib(sslNames);
        auto crypto = openLib(cryptoNames);
        if (ssl is null || crypto is null)
            throw new ConnectionException(
                    "wss:// needs OpenSSL 1.1 or 3.x installed (could not load libssl/libcrypto)");

        T bind(T)(void* lib, string name)
        {
            auto p = sym(lib, name);
            if (p is null)
                throw new ConnectionException("OpenSSL is missing symbol " ~ name);
            return cast(T) p;
        }

        p_OPENSSL_init_ssl = bind!t_OPENSSL_init_ssl(ssl, "OPENSSL_init_ssl");
        p_TLS_client_method = bind!t_TLS_client_method(ssl, "TLS_client_method");
        p_SSL_CTX_new = bind!t_SSL_CTX_new(ssl, "SSL_CTX_new");
        p_SSL_CTX_free = bind!t_SSL_CTX_free(ssl, "SSL_CTX_free");
        p_SSL_CTX_ctrl = bind!t_SSL_CTX_ctrl(ssl, "SSL_CTX_ctrl");
        p_SSL_CTX_set_verify = bind!t_SSL_CTX_set_verify(ssl, "SSL_CTX_set_verify");
        p_SSL_CTX_set_default_verify_paths = bind!t_SSL_CTX_set_default_verify_paths(ssl,
                "SSL_CTX_set_default_verify_paths");
        p_SSL_CTX_load_verify_locations = bind!t_SSL_CTX_load_verify_locations(ssl, "SSL_CTX_load_verify_locations");
        p_SSL_new = bind!t_SSL_new(ssl, "SSL_new");
        p_SSL_free = bind!t_SSL_free(ssl, "SSL_free");
        p_SSL_set_fd = bind!t_SSL_set_fd(ssl, "SSL_set_fd");
        p_SSL_ctrl = bind!t_SSL_ctrl(ssl, "SSL_ctrl");
        p_SSL_set1_host = bind!t_SSL_set1_host(ssl, "SSL_set1_host");
        p_SSL_connect = bind!t_SSL_connect(ssl, "SSL_connect");
        p_SSL_read = bind!t_SSL_read(ssl, "SSL_read");
        p_SSL_write = bind!t_SSL_write(ssl, "SSL_write");
        p_SSL_pending = bind!t_SSL_pending(ssl, "SSL_pending");
        p_SSL_shutdown = bind!t_SSL_shutdown(ssl, "SSL_shutdown");
        p_SSL_get_error = bind!t_SSL_get_error(ssl, "SSL_get_error");
        p_SSL_get_verify_result = bind!t_SSL_get_verify_result(ssl, "SSL_get_verify_result");
        p_ERR_get_error = bind!t_ERR_get_error(crypto, "ERR_get_error");
        p_ERR_error_string_n = bind!t_ERR_error_string_n(crypto, "ERR_error_string_n");

        p_OPENSSL_init_ssl(0, null);
        sslLoaded = true;
    }
}

private string sslErrors()
{
    string r;
    char[256] buf;
    while (true)
    {
        immutable e = p_ERR_get_error();
        if (e == 0)
            break;
        p_ERR_error_string_n(e, buf.ptr, buf.length);
        if (r.length)
            r ~= "; ";
        r ~= fromStringz(buf.ptr).idup;
    }
    return r.length ? r : "unknown TLS error";
}

/// TLS over an already connected socket. Verifies the certificate chain and host name.
class TlsStream : Stream
{
    private enum SSL_VERIFY_PEER = 1;
    private enum SSL_CTRL_SET_TLSEXT_HOSTNAME = 55;
    private enum SSL_CTRL_SET_MIN_PROTO_VERSION = 123;
    private enum TLS1_2_VERSION = 0x0303;
    private enum SSL_ERROR_WANT_READ = 2;
    private enum SSL_ERROR_WANT_WRITE = 3;
    private enum SSL_ERROR_SYSCALL = 5;
    private enum SSL_ERROR_ZERO_RETURN = 6;

    private Socket sock;
    private SocketSet set;
    private void* ctx;
    private void* ssl;
    private Mutex mtx; // OpenSSL objects are not thread safe
    private bool dead;

    /// `caFile` adds an extra trusted CA bundle (PEM); the system roots are always used.
    this(Socket s, string host, string caFile = "")
    {
        loadOpenSsl();
        sock = s;
        set = new SocketSet(1);
        mtx = new Mutex;

        ctx = p_SSL_CTX_new(p_TLS_client_method());
        if (ctx is null)
            throw new ConnectionException("SSL_CTX_new failed: " ~ sslErrors());
        p_SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null);
        p_SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, null);
        p_SSL_CTX_set_default_verify_paths(ctx);
        if (caFile.length && p_SSL_CTX_load_verify_locations(ctx, caFile.toStringz, null) != 1)
        {
            freeAll();
            throw new ConnectionException("could not load CA file " ~ caFile);
        }

        ssl = p_SSL_new(ctx);
        if (ssl is null)
        {
            freeAll();
            throw new ConnectionException("SSL_new failed: " ~ sslErrors());
        }
        p_SSL_set_fd(ssl, cast(int) sock.handle);
        p_SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, cast(void*) host.toStringz); // SNI
        p_SSL_set1_host(ssl, host.toStringz); // certificate must match this name

        immutable r = p_SSL_connect(ssl);
        if (r != 1)
        {
            immutable err = p_SSL_get_error(ssl, r);
            immutable detail = sslErrors();
            immutable verify = p_SSL_get_verify_result(ssl);
            freeAll();
            import std.conv : to;

            throw new ConnectionException("TLS handshake with " ~ host ~ " failed (ssl error " ~ err.to!string
                    ~ (verify != 0 ? ", certificate verify code " ~ verify.to!string : "") ~ "): " ~ detail);
        }
    }

    private void freeAll() nothrow
    {
        if (ssl !is null)
        {
            p_SSL_free(ssl);
            ssl = null;
        }
        if (ctx !is null)
        {
            p_SSL_CTX_free(ctx);
            ctx = null;
        }
    }

    ptrdiff_t read(ubyte[] buf, Duration wait)
    {
        if (dead)
            throw new ConnectionException("connection closed");

        int pending;
        synchronized (mtx)
            pending = ssl !is null ? p_SSL_pending(ssl) : 0;

        if (pending == 0)
        {
            set.reset();
            set.add(sock);
            if (Socket.select(set, null, null, wait) <= 0)
                return 0;
        }

        synchronized (mtx)
        {
            if (ssl is null)
                throw new ConnectionException("connection closed");
            immutable n = p_SSL_read(ssl, buf.ptr, cast(int) buf.length);
            if (n > 0)
                return n;
            immutable err = p_SSL_get_error(ssl, n);
            switch (err)
            {
            case SSL_ERROR_WANT_READ:
            case SSL_ERROR_WANT_WRITE:
                return 0;
            case SSL_ERROR_ZERO_RETURN:
                return -1;
            case SSL_ERROR_SYSCALL:
                if (n == 0)
                    return -1; // peer closed without close_notify
                goto default;
            default:
                throw new ConnectionException("TLS read failed: " ~ sslErrors());
            }
        }
    }

    void writeAll(const(ubyte)[] data)
    {
        while (data.length)
        {
            synchronized (mtx)
            {
                if (ssl is null || dead)
                    throw new ConnectionException("connection closed");
                immutable chunk = data.length > int.max ? int.max : cast(int) data.length;
                immutable n = p_SSL_write(ssl, data.ptr, chunk);
                if (n > 0)
                {
                    data = data[n .. $];
                    continue;
                }
                immutable err = p_SSL_get_error(ssl, n);
                if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE)
                    continue;
                throw new ConnectionException("TLS write failed: " ~ sslErrors());
            }
        }
    }

    void abort() nothrow
    {
        dead = true;
        try
            sock.shutdown(SocketShutdown.BOTH);
        catch (Exception)
        {
        }
    }

    void close() nothrow
    {
        immutable wasAborted = dead;
        dead = true;
        try
        {
            synchronized (mtx)
            {
                // A close_notify only makes sense on a connection that is still healthy.
                if (ssl !is null && !wasAborted)
                    p_SSL_shutdown(ssl);
                freeAll();
            }
            sock.close();
        }
        catch (Exception)
        {
        }
    }
}

/// Open a TCP connection with a timeout. Tries every resolved address.
Socket tcpConnect(string host, ushort port, Duration timeout)
{
    import std.conv : to;

    Address[] addrs;
    try
        addrs = getAddress(host, port);
    catch (SocketException e)
        throw new ConnectionException("cannot resolve " ~ host ~ ": " ~ e.msg);

    string lastErr = "no addresses";
    foreach (a; addrs)
    {
        auto s = new Socket(a.addressFamily, SocketType.STREAM, ProtocolType.TCP);
        try
        {
            s.blocking = false;
            s.connect(a);
        }
        catch (SocketException)
        {
            // non-blocking connect reports "in progress"; we wait below
        }
        auto ws = new SocketSet(1);
        auto es = new SocketSet(1);
        ws.add(s);
        es.add(s);
        immutable n = Socket.select(null, ws, es, timeout);
        if (n > 0 && ws.isSet(s) && !es.isSet(s))
        {
            int soErr;
            s.getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, soErr);
            if (soErr == 0)
            {
                s.blocking = true;
                try
                    s.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, 1);
                catch (SocketException)
                {
                }
                return s;
            }
            lastErr = "connect error " ~ soErr.to!string;
        }
        else
            lastErr = n == 0 ? "timed out" : "connection refused";
        s.close();
    }
    throw new ConnectionException("cannot connect to " ~ host ~ ":" ~ port.to!string ~ " (" ~ lastErr ~ ")");
}
