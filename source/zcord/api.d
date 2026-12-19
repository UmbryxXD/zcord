/// Typed wrappers over the Discord REST API.
module zcord.api;

import std.conv : to;
import std.datetime : SysTime, Clock, UTC, dur;
import std.json;
import std.typecons : Nullable;
import zcord.errors;
import zcord.json;
import zcord.models;
import zcord.rest;
import zcord.snowflake;

/// Everything you can ask Discord over HTTP.
///
/// Every method throws `HttpException` on failure (check `.status` / `.code`).
class Api
{
    RestClient rest;

    this(RestClient rest)
    {
        this.rest = rest;
    }

    this(string token)
    {
        this.rest = new RestClient(token);
    }

    // ------------------------------------------------------------ helpers

    private static string id(Snowflake s) @safe
    {
        return s.toString;
    }

    private JSONValue get(string path, string[string] q = null)
    {
        return rest.request("GET", path, JSONValue.init, false, q);
    }

    private JSONValue send(string method, string path, JSONValue body_, string reason = "")
    {
        return rest.request(method, path, body_, true, null, reason);
    }

    private JSONValue noBody(string method, string path, string reason = "")
    {
        return rest.request(method, path, JSONValue.init, false, null, reason);
    }

    /// Turn a MessageCreate into the JSON Discord expects.
    static JSONValue messageJson(MessageCreate m, int extraFlags = 0)
    {
        int flags = m.flags.isNull ? 0 : m.flags.get;
        flags |= extraFlags;
        if (m.suppressNotifications)
            flags |= messageFlagSuppressNotifications;
        if (flags)
            m.flags = flags;
        return toJson(m);
    }

    private JSONValue sendMessageBody(string method, string path, MessageCreate m, int extraFlags = 0, string reason = "")
    {
        auto j = messageJson(m, extraFlags);
        if (m.files.length)
            return rest.requestMultipart(method, path, j, m.files, reason);
        return send(method, path, j, reason);
    }

    // ----------------------------------------------------------- messages

    Message sendMessage(Snowflake channel, MessageCreate m)
    {
        return fromJson!Message(sendMessageBody("POST", "/channels/" ~ id(channel) ~ "/messages", m));
    }

    Message sendMessage(Snowflake channel, string content)
    {
        return sendMessage(channel, MessageCreate(content));
    }

    Message editMessage(Snowflake channel, Snowflake message, MessageCreate m)
    {
        return fromJson!Message(sendMessageBody("PATCH", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message), m));
    }

    Message editMessage(Snowflake channel, Snowflake message, string content)
    {
        return editMessage(channel, message, MessageCreate(content));
    }

    void deleteMessage(Snowflake channel, Snowflake message, string reason = "")
    {
        noBody("DELETE", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message), reason);
    }

    /// Delete 2-100 messages younger than 14 days.
    void bulkDelete(Snowflake channel, Snowflake[] messages, string reason = "")
    {
        if (messages.length < 2 || messages.length > 100)
            throw new DiscordException("bulkDelete needs between 2 and 100 messages");
        JSONValue b = parseJSON("{}");
        b["messages"] = toJson(messages);
        send("POST", "/channels/" ~ id(channel) ~ "/messages/bulk-delete", b, reason);
    }

    Message getMessage(Snowflake channel, Snowflake message)
    {
        return fromJson!Message(get("/channels/" ~ id(channel) ~ "/messages/" ~ id(message)));
    }

    /// Newest first. `before`/`after`/`around` are optional anchors (pass at most one).
    Message[] getMessages(Snowflake channel, uint limit = 50, Snowflake before = Snowflake.none,
            Snowflake after = Snowflake.none, Snowflake around = Snowflake.none)
    {
        string[string] q;
        q["limit"] = limit.to!string;
        if (!before.isNone)
            q["before"] = id(before);
        if (!after.isNone)
            q["after"] = id(after);
        if (!around.isNone)
            q["around"] = id(around);
        return fromJson!(Message[])(get("/channels/" ~ id(channel) ~ "/messages", q));
    }

    void pin(Snowflake channel, Snowflake message, string reason = "")
    {
        noBody("PUT", "/channels/" ~ id(channel) ~ "/pins/" ~ id(message), reason);
    }

    void unpin(Snowflake channel, Snowflake message, string reason = "")
    {
        noBody("DELETE", "/channels/" ~ id(channel) ~ "/pins/" ~ id(message), reason);
    }

    void triggerTyping(Snowflake channel)
    {
        noBody("POST", "/channels/" ~ id(channel) ~ "/typing");
    }

    // ---------------------------------------------------------- reactions

    /// `emoji` is a unicode emoji ("👍") or `name:id` for custom ones (see `Emoji.forReaction`).
    void addReaction(Snowflake channel, Snowflake message, string emoji)
    {
        noBody("PUT", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message) ~ "/reactions/" ~ reactionPath(emoji) ~ "/@me");
    }

    void removeOwnReaction(Snowflake channel, Snowflake message, string emoji)
    {
        noBody("DELETE", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message) ~ "/reactions/" ~ reactionPath(emoji) ~ "/@me");
    }

    void removeUserReaction(Snowflake channel, Snowflake message, string emoji, Snowflake user)
    {
        noBody("DELETE", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message) ~ "/reactions/"
                ~ reactionPath(emoji) ~ "/" ~ id(user));
    }

    void removeAllReactions(Snowflake channel, Snowflake message)
    {
        noBody("DELETE", "/channels/" ~ id(channel) ~ "/messages/" ~ id(message) ~ "/reactions");
    }

    private static string reactionPath(string emoji)
    {
        import std.uri : encodeComponent;

        return encodeComponent(emoji);
    }

    // ----------------------------------------------------------- channels

    Channel getChannel(Snowflake channel)
    {
        return fromJson!Channel(get("/channels/" ~ id(channel)));
    }

    void deleteChannel(Snowflake channel, string reason = "")
    {
        noBody("DELETE", "/channels/" ~ id(channel), reason);
    }

    /// Open (or fetch) a DM channel with a user.
    Channel createDm(Snowflake user)
    {
        JSONValue b = parseJSON("{}");
        b["recipient_id"] = id(user);
        return fromJson!Channel(send("POST", "/users/@me/channels", b));
    }

    /// Send a DM straight to a user.
    Message dm(Snowflake user, MessageCreate m)
    {
        return sendMessage(createDm(user).id, m);
    }

    Message dm(Snowflake user, string content)
    {
        return dm(user, MessageCreate(content));
    }

    // ------------------------------------------------------------- guilds

    Guild getGuild(Snowflake guild)
    {
        return fromJson!Guild(get("/guilds/" ~ id(guild), ["with_counts": "true"]));
    }

    Channel[] getGuildChannels(Snowflake guild)
    {
        return fromJson!(Channel[])(get("/guilds/" ~ id(guild) ~ "/channels"));
    }

    Role[] getGuildRoles(Snowflake guild)
    {
        return fromJson!(Role[])(get("/guilds/" ~ id(guild) ~ "/roles"));
    }

    Member getMember(Snowflake guild, Snowflake user)
    {
        auto m = fromJson!Member(get("/guilds/" ~ id(guild) ~ "/members/" ~ id(user)));
        m.guildId = guild;
        return m;
    }

    /// Needs the Guild Members privileged intent.
    Member[] listMembers(Snowflake guild, uint limit = 100, Snowflake after = Snowflake.none)
    {
        string[string] q;
        q["limit"] = limit.to!string;
        if (!after.isNone)
            q["after"] = id(after);
        auto ms = fromJson!(Member[])(get("/guilds/" ~ id(guild) ~ "/members", q));
        foreach (ref m; ms)
            m.guildId = guild;
        return ms;
    }

    void kick(Snowflake guild, Snowflake user, string reason = "")
    {
        noBody("DELETE", "/guilds/" ~ id(guild) ~ "/members/" ~ id(user), reason);
    }

    /// `deleteMessageSeconds` removes that much of the user's recent history (max 7 days).
    void ban(Snowflake guild, Snowflake user, string reason = "", uint deleteMessageSeconds = 0)
    {
        JSONValue b = parseJSON("{}");
        if (deleteMessageSeconds)
            b["delete_message_seconds"] = cast(long) deleteMessageSeconds;
        send("PUT", "/guilds/" ~ id(guild) ~ "/bans/" ~ id(user), b, reason);
    }

    void unban(Snowflake guild, Snowflake user, string reason = "")
    {
        noBody("DELETE", "/guilds/" ~ id(guild) ~ "/bans/" ~ id(user), reason);
    }

    /// Time a member out until `until`; pass `SysTime.init` to lift it.
    void timeout(Snowflake guild, Snowflake user, SysTime until, string reason = "")
    {
        JSONValue b = parseJSON("{}");
        b["communication_disabled_until"] = until == SysTime.init ? JSONValue(null)
            : JSONValue(until.toUTC.toISOExtString);
        send("PATCH", "/guilds/" ~ id(guild) ~ "/members/" ~ id(user), b, reason);
    }

    /// Time a member out for a duration from now.
    void timeoutFor(Snowflake guild, Snowflake user, long seconds, string reason = "")
    {
        timeout(guild, user, Clock.currTime(UTC()) + dur!"seconds"(seconds), reason);
    }

    void setNickname(Snowflake guild, Snowflake user, string nick, string reason = "")
    {
        JSONValue b = parseJSON("{}");
        b["nick"] = nick.length ? JSONValue(nick) : JSONValue(null);
        send("PATCH", "/guilds/" ~ id(guild) ~ "/members/" ~ id(user), b, reason);
    }

    void addRole(Snowflake guild, Snowflake user, Snowflake role, string reason = "")
    {
        noBody("PUT", "/guilds/" ~ id(guild) ~ "/members/" ~ id(user) ~ "/roles/" ~ id(role), reason);
    }

    void removeRole(Snowflake guild, Snowflake user, Snowflake role, string reason = "")
    {
        noBody("DELETE", "/guilds/" ~ id(guild) ~ "/members/" ~ id(user) ~ "/roles/" ~ id(role), reason);
    }

    // -------------------------------------------------------------- users

    User getUser(Snowflake user)
    {
        return fromJson!User(get("/users/" ~ id(user)));
    }

    User getCurrentUser()
    {
        return fromJson!User(get("/users/@me"));
    }

    /// Recommended shard count and session limits.
    JSONValue getGatewayBot()
    {
        return get("/gateway/bot");
    }

    // ----------------------------------------------------- slash commands

    /// Replace ALL global commands with `cmds` (bulk overwrite). Can take up to an hour to show up.
    void registerGlobalCommands(Snowflake application, SlashCommand[] cmds)
    {
        send("PUT", "/applications/" ~ id(application) ~ "/commands", toJson(cmds));
    }

    /// Replace the commands of one guild. Updates instantly, handy while developing.
    void registerGuildCommands(Snowflake application, Snowflake guild, SlashCommand[] cmds)
    {
        send("PUT", "/applications/" ~ id(application) ~ "/guilds/" ~ id(guild) ~ "/commands", toJson(cmds));
    }

    // -------------------------------------------------------- interactions

    /// First response to an interaction (must happen within 3 seconds).
    void interactionResponse(Snowflake interactionId, string token, InteractionCallbackType type, JSONValue data = JSONValue.init)
    {
        JSONValue b = parseJSON("{}");
        b["type"] = cast(int) type;
        if (data.type != JSONType.null_)
            b["data"] = data;
        rest.request("POST", "/interactions/" ~ id(interactionId) ~ "/" ~ token ~ "/callback", b, true,
                null, "", false);
    }

    /// Reply with a message, multipart if it has files.
    void interactionMessage(Snowflake interactionId, string token, MessageCreate m, bool ephemeral = false,
            InteractionCallbackType type = InteractionCallbackType.channelMessageWithSource)
    {
        auto data = messageJson(m, ephemeral ? messageFlagEphemeral : 0);
        if (m.files.length)
        {
            JSONValue b = parseJSON("{}");
            b["type"] = cast(int) type;
            b["data"] = data;
            rest.requestMultipart("POST", "/interactions/" ~ id(interactionId) ~ "/" ~ token ~ "/callback", b, m.files);
            return;
        }
        interactionResponse(interactionId, token, type, data);
    }

    /// Edit the original response (or the deferred "thinking..." message).
    Message editOriginalResponse(Snowflake application, string token, MessageCreate m)
    {
        return fromJson!Message(sendMessageWebhook("PATCH", "/webhooks/" ~ id(application) ~ "/" ~ token ~ "/messages/@original", m));
    }

    void deleteOriginalResponse(Snowflake application, string token)
    {
        rest.request("DELETE", "/webhooks/" ~ id(application) ~ "/" ~ token ~ "/messages/@original",
                JSONValue.init, false, null, "", false);
    }

    /// Extra message after the first response.
    Message followup(Snowflake application, string token, MessageCreate m, bool ephemeral = false)
    {
        auto j = messageJson(m, ephemeral ? messageFlagEphemeral : 0);
        JSONValue r;
        if (m.files.length)
            r = rest.requestMultipart("POST", "/webhooks/" ~ id(application) ~ "/" ~ token ~ "?wait=true", j, m.files);
        else
            r = rest.request("POST", "/webhooks/" ~ id(application) ~ "/" ~ token, j, true, ["wait": "true"], "", false);
        return fromJson!Message(r);
    }

    Message editFollowup(Snowflake application, string token, Snowflake message, MessageCreate m)
    {
        return fromJson!Message(sendMessageWebhook("PATCH", "/webhooks/" ~ id(application) ~ "/" ~ token ~ "/messages/" ~ id(message), m));
    }

    void deleteFollowup(Snowflake application, string token, Snowflake message)
    {
        rest.request("DELETE", "/webhooks/" ~ id(application) ~ "/" ~ token ~ "/messages/" ~ id(message),
                JSONValue.init, false, null, "", false);
    }

    private JSONValue sendMessageWebhook(string method, string path, MessageCreate m)
    {
        auto j = messageJson(m);
        if (m.files.length)
            return rest.requestMultipart(method, path, j, m.files);
        return rest.request(method, path, j, true, null, "", false);
    }

    /// Post through a webhook URL's id and token.
    Message executeWebhook(Snowflake webhook, string token, MessageCreate m, string username = "", string avatarUrl = "")
    {
        auto j = messageJson(m);
        if (username.length)
            j["username"] = username;
        if (avatarUrl.length)
            j["avatar_url"] = avatarUrl;
        JSONValue r;
        if (m.files.length)
            r = rest.requestMultipart("POST", "/webhooks/" ~ id(webhook) ~ "/" ~ token ~ "?wait=true", j, m.files);
        else
            r = rest.request("POST", "/webhooks/" ~ id(webhook) ~ "/" ~ token, j, true, ["wait": "true"], "", false);
        return fromJson!Message(r);
    }
}

// Exercise the wire format through a fake transport.
unittest
{
    import core.time : Duration;

    auto rc = new RestClient("tok");
    string lastMethod, lastUrl, lastBody;
    rc.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        lastMethod = method;
        lastUrl = url;
        lastBody = cast(string) b.idup;
        if (method == "POST" && url[$ - 9 .. $] == "/messages")
            return RestResponse(200, `{"id":"99","channel_id":"5","content":"hello"}`, null);
        return RestResponse(204, "", null);
    };
    auto api = new Api(rc);

    auto msg = api.sendMessage(Snowflake(5), "hello");
    assert(msg.id.value == 99 && msg.content == "hello");
    assert(lastMethod == "POST" && lastUrl == "https://discord.com/api/v10/channels/5/messages");
    assert(parseJSON(lastBody)["content"].str == "hello");

    api.addReaction(Snowflake(5), Snowflake(99), "👍");
    assert(lastMethod == "PUT");
    assert(lastUrl == "https://discord.com/api/v10/channels/5/messages/99/reactions/%F0%9F%91%8D/@me");

    api.ban(Snowflake(1), Snowflake(2), "spam", 3600);
    assert(lastMethod == "PUT" && lastUrl.length && parseJSON(lastBody)["delete_message_seconds"].integer == 3600);

    bool threw;
    try
        api.bulkDelete(Snowflake(1), [Snowflake(2)]);
    catch (DiscordException)
        threw = true;
    assert(threw);

    // Suppressing notifications and ephemeral set the right flag bits.
    auto mc = MessageCreate("x");
    mc.suppressNotifications = true;
    assert(Api.messageJson(mc, messageFlagEphemeral)["flags"].integer == (64 | 4096));

    // Interaction callbacks go to the callback URL without an Authorization header.
    string authSeen = "unset";
    rc.transport = delegate RestResponse(string method, string url, string[string] h, const(ubyte)[] b, bool hb) {
        lastUrl = url;
        lastBody = cast(string) b.idup;
        authSeen = ("Authorization" in h) ? h["Authorization"] : "";
        return RestResponse(204, "", null);
    };
    api.interactionMessage(Snowflake(7), "tkn", MessageCreate("pong"), true);
    assert(lastUrl == "https://discord.com/api/v10/interactions/7/tkn/callback");
    assert(authSeen == "");
    auto cb = parseJSON(lastBody);
    assert(cb["type"].integer == 4 && cb["data"]["flags"].integer == 64 && cb["data"]["content"].str == "pong");
}
