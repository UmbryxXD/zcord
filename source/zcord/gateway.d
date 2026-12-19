/// Discord Gateway (v10) connection: heartbeat, identify, resume, reconnect.
module zcord.gateway;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.conv : to;
import std.json;
import std.random : uniform, uniform01;
import zcord.errors;
import zcord.log;
import zcord.websocket;

/// Gateway opcodes.
enum GatewayOp : int
{
    dispatch = 0,
    heartbeat = 1,
    identify = 2,
    presenceUpdate = 3,
    voiceStateUpdate = 4,
    resume = 6,
    reconnect = 7,
    requestGuildMembers = 8,
    invalidSession = 9,
    hello = 10,
    heartbeatAck = 11,
}

/// How a close code should be handled.
enum CloseAction
{
    resume, /// reconnect and RESUME
    reidentify, /// reconnect with a fresh session
    fatal, /// do not reconnect
}

/// Classify a gateway close code (https://discord.com/developers/docs/topics/opcodes-and-status-codes).
CloseAction classifyClose(int code) pure nothrow @nogc @safe
{
    switch (code)
    {
    case 4004: // authentication failed
    case 4010: // invalid shard
    case 4011: // sharding required
    case 4012: // invalid API version
    case 4013: // invalid intents
    case 4014: // disallowed intents
        return CloseAction.fatal;
    case 4007: // invalid seq
    case 4009: // session timed out
        return CloseAction.reidentify;
    default:
        return CloseAction.resume;
    }
}

/// Human readable reason for the fatal codes.
string describeClose(int code) pure nothrow @safe
{
    switch (code)
    {
    case 4004:
        return "authentication failed: the bot token is wrong";
    case 4010:
        return "invalid shard";
    case 4011:
        return "sharding required: this bot is in too many guilds for one shard";
    case 4012:
        return "invalid API version";
    case 4013:
        return "invalid intents value";
    case 4014:
        return "disallowed intents: enable the privileged intents (message content / members / presence) for this bot in the Discord developer portal";
    default:
        return "";
    }
}

@safe unittest
{
    assert(classifyClose(4004) == CloseAction.fatal);
    assert(classifyClose(4014) == CloseAction.fatal);
    assert(classifyClose(4009) == CloseAction.reidentify);
    assert(classifyClose(4000) == CloseAction.resume);
    assert(classifyClose(1006) == CloseAction.resume);
    assert(describeClose(4014).length > 0);
}

/// Runs one logical gateway session, reconnecting as needed.
class Gateway
{
    string token;
    uint intents;
    /// Gateway host. The `?v=10&encoding=json` query is added for you.
    string baseUrl = "wss://gateway.discord.gg";
    /// Extra CA bundle for wss:// (mostly for tests).
    string caFile;
    uint shardId = 0;
    uint shardCount = 1;
    Logger logger;

    /// Called for every DISPATCH (opcode 0) on the gateway thread. Keep it quick.
    void delegate(string name, JSONValue data) onDispatch;
    /// Called once the session is ready (after READY) and after a successful resume.
    void delegate(bool resumed) onSession;

    private WebSocket ws;
    private shared bool stopped;
    private shared long latency = -1;

    // session state
    private string sessionId;
    private string resumeUrl;
    private long seq = -1;

    // heartbeat state
    private long heartbeatMs;
    private MonoTime nextBeat;
    private MonoTime beatSentAt;
    private bool ackReceived = true;
    private bool helloSeen;

    private JSONValue presence;
    private bool hasPresence;
    private MonoTime lastIdentify;
    private bool everIdentified;

    this(string token, uint intents, Logger logger = null)
    {
        this.token = token;
        this.intents = intents;
        this.logger = logger is null ? new Logger : logger;
    }

    /// Round trip time of the last heartbeat in ms, or -1 if unknown.
    @property long latencyMs() const
    {
        return atomicLoad(latency);
    }

    @property bool isStopped() const
    {
        return atomicLoad(stopped);
    }

    /// Ask `run` to return. Safe from any thread.
    void stop()
    {
        atomicStore(stopped, true);
    }

    /// Connect and stay connected until `stop` is called or a fatal error occurs.
    /// Throws `GatewayFatalException` for unrecoverable close codes.
    void run()
    {
        atomicStore(stopped, false);
        int failures = 0;

        while (!isStopped)
        {
            bool gotSession = false;
            try
            {
                gotSession = runConnection();
            }
            catch (ConnectionException e)
            {
                logger.warn("gateway connection lost: " ~ e.msg);
            }
            if (ws !is null)
            {
                ws.abort();
                ws.close();
            }
            if (isStopped)
                break;

            failures = gotSession ? 0 : failures + 1;
            immutable delay = failures == 0 ? 1000 : cast(long) uniform!"[]"(500, 1000) * (1 << (failures > 6 ? 6 : failures)) / 500;
            logger.info("reconnecting in " ~ delay.to!string ~ " ms");
            sleepInterruptibly(msecs(delay));
        }
    }

    /// One connection attempt. Returns true if a session was established.
    private bool runConnection()
    {
        immutable canResume = sessionId.length && seq >= 0;
        string base = canResume && resumeUrl.length ? resumeUrl : baseUrl;
        immutable url = base ~ "/?v=10&encoding=json";

        ws = new WebSocket;
        ws.caFile = caFile;
        logger.debug_("connecting to " ~ url);
        ws.connect(url);

        helloSeen = false;
        ackReceived = true;
        bool established = false;
        bool resumeNow = canResume;

        while (!isStopped)
        {
            WsMessage m;
            if (ws.read(m, 50.msecs))
            {
                final switch (m.kind)
                {
                case WsMessage.Kind.close:
                    handleClose(m.closeCode, m.closeReason);
                    return established;
                case WsMessage.Kind.binary:
                    logger.warn("ignoring unexpected binary gateway message");
                    break;
                case WsMessage.Kind.text:
                    handleText(m.text, resumeNow, established);
                    break;
                }
            }
            if (helloSeen)
                heartbeatTick();
        }

        // Asked to stop: leave politely. 1000 ends the session on Discord's side.
        try
            ws.sendClose(1000, "client shutdown");
        catch (Exception)
        {
        }
        return established;
    }

    private void handleClose(int code, string reason)
    {
        logger.info("gateway closed: " ~ code.to!string ~ (reason.length ? " " ~ reason : ""));
        final switch (classifyClose(code))
        {
        case CloseAction.fatal:
            throw new GatewayFatalException(code, describeClose(code));
        case CloseAction.reidentify:
            clearSession();
            break;
        case CloseAction.resume:
            break;
        }
    }

    private void clearSession()
    {
        sessionId = "";
        resumeUrl = "";
        seq = -1;
    }

    private void handleText(string text, ref bool resumeNow, ref bool established)
    {
        JSONValue p;
        try
            p = parseJSON(text);
        catch (JSONException e)
        {
            logger.warn("gateway sent invalid JSON: " ~ e.msg);
            return;
        }
        if (p.type != JSONType.object)
            return;

        if (auto s = "s" in p.object)
            if (s.type == JSONType.integer)
                seq = s.integer;

        immutable op = cast(int) p["op"].integer;
        switch (op)
        {
        case GatewayOp.hello:
            heartbeatMs = p["d"]["heartbeat_interval"].integer;
            helloSeen = true;
            ackReceived = true;
            // First beat after a random fraction of the interval, as the docs require.
            nextBeat = MonoTime.currTime + msecs(cast(long)(heartbeatMs * uniform01()));
            if (resumeNow)
                sendResume();
            else
                sendIdentify();
            break;

        case GatewayOp.dispatch:
            immutable name = p["t"].str;
            auto d = "d" in p.object;
            if (name == "READY")
            {
                sessionId = (*d)["session_id"].str;
                if (auto r = "resume_gateway_url" in d.object)
                    resumeUrl = r.str;
                established = true;
                logger.info("gateway ready (session " ~ sessionId ~ ")");
                if (onSession !is null)
                    onSession(false);
            }
            else if (name == "RESUMED")
            {
                established = true;
                logger.info("gateway session resumed");
                if (onSession !is null)
                    onSession(true);
            }
            if (onDispatch !is null)
                onDispatch(name, d !is null ? *d : JSONValue(null));
            break;

        case GatewayOp.heartbeat:
            sendHeartbeat(); // server asked for one right now
            break;

        case GatewayOp.reconnect:
            logger.info("gateway asked us to reconnect");
            ws.abort();
            throw new ConnectionException("server requested reconnect");

        case GatewayOp.invalidSession:
            immutable resumable = p["d"].type == JSONType.true_;
            logger.info(resumable ? "invalid session (resumable)" : "invalid session");
            // The docs ask for a random 1-5 second wait before trying again.
            sleepInterruptibly(msecs(uniform!"[]"(1000, 5000)));
            if (isStopped)
                return;
            if (resumable && sessionId.length)
                sendResume();
            else
            {
                clearSession();
                resumeNow = false;
                sendIdentify();
            }
            break;

        case GatewayOp.heartbeatAck:
            ackReceived = true;
            atomicStore(latency, (MonoTime.currTime - beatSentAt).total!"msecs");
            break;

        default:
            logger.debug_("ignoring gateway opcode " ~ op.to!string);
        }
    }

    private void heartbeatTick()
    {
        if (MonoTime.currTime < nextBeat)
            return;
        if (!ackReceived)
        {
            logger.warn("no heartbeat ACK, connection looks dead");
            ws.abort();
            throw new ConnectionException("heartbeat timeout");
        }
        sendHeartbeat();
        nextBeat = MonoTime.currTime + msecs(heartbeatMs);
    }

    private void sendHeartbeat()
    {
        JSONValue p = parseJSON("{}");
        p["op"] = cast(int) GatewayOp.heartbeat;
        p["d"] = seq >= 0 ? JSONValue(seq) : JSONValue(null);
        ackReceived = false;
        beatSentAt = MonoTime.currTime;
        ws.sendText(p.toString);
    }

    private void sendIdentify()
    {
        // Discord allows one identify per 5 seconds per shard group.
        if (everIdentified)
        {
            immutable since = MonoTime.currTime - lastIdentify;
            if (since < 5.seconds)
                sleepInterruptibly(5.seconds - since);
        }
        JSONValue d = parseJSON("{}");
        d["token"] = token;
        d["intents"] = cast(long) intents;
        d["large_threshold"] = 250;
        JSONValue props = parseJSON("{}");
        version (linux)
            props["os"] = "linux";
        else version (Windows)
            props["os"] = "windows";
        else version (OSX)
            props["os"] = "macos";
        else
            props["os"] = "other";
        props["browser"] = "zcord";
        props["device"] = "zcord";
        d["properties"] = props;
        if (shardCount > 1)
            d["shard"] = JSONValue([JSONValue(cast(long) shardId), JSONValue(cast(long) shardCount)]);
        if (hasPresence)
            d["presence"] = presence;

        JSONValue p = parseJSON("{}");
        p["op"] = cast(int) GatewayOp.identify;
        p["d"] = d;
        lastIdentify = MonoTime.currTime;
        everIdentified = true;
        ws.sendText(p.toString);
    }

    private void sendResume()
    {
        JSONValue d = parseJSON("{}");
        d["token"] = token;
        d["session_id"] = sessionId;
        d["seq"] = seq;
        JSONValue p = parseJSON("{}");
        p["op"] = cast(int) GatewayOp.resume;
        p["d"] = d;
        ws.sendText(p.toString);
    }

    /// Send any gateway payload. Safe from any thread once connected.
    void send(int op, JSONValue d)
    {
        if (ws is null || !ws.isOpen)
            throw new ConnectionException("gateway is not connected");
        JSONValue p = parseJSON("{}");
        p["op"] = op;
        p["d"] = d;
        ws.sendText(p.toString);
    }

    /// Set the bot's presence. `status` is online, idle, dnd or invisible.
    /// `activityType`: 0 playing, 1 streaming, 2 listening, 3 watching, 4 custom, 5 competing.
    void setPresence(string status, string activity = "", int activityType = 0)
    {
        JSONValue d = parseJSON("{}");
        d["since"] = JSONValue(null);
        d["status"] = status;
        d["afk"] = false;
        JSONValue[] acts;
        if (activity.length)
        {
            JSONValue a = parseJSON("{}");
            a["name"] = activity;
            a["type"] = activityType;
            if (activityType == 4)
                a["state"] = activity;
            acts ~= a;
        }
        d["activities"] = JSONValue(acts);
        presence = d;
        hasPresence = true;
        if (ws !is null && ws.isOpen && sessionId.length)
            send(GatewayOp.presenceUpdate, d);
    }

    /// Ask for the members of a guild (needs the guild members intent).
    void requestGuildMembers(string guildId, string query = "", int limit = 0)
    {
        JSONValue d = parseJSON("{}");
        d["guild_id"] = guildId;
        d["query"] = query;
        d["limit"] = limit;
        send(GatewayOp.requestGuildMembers, d);
    }

    private void sleepInterruptibly(Duration d)
    {
        immutable end = MonoTime.currTime + d;
        while (!isStopped && MonoTime.currTime < end)
        {
            immutable left = end - MonoTime.currTime;
            Thread.sleep(left < 50.msecs ? left : 50.msecs);
        }
    }
}
