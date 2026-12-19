/// The high level bot client: events, slash commands, components, prefix commands.
module zcord.client;

import core.atomic : atomicLoad, atomicStore;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : msecs;
import std.algorithm : canFind, startsWith, map;
import std.array : array;
import std.conv : to;
import std.json;
import std.string : strip, split, toLower, indexOf, stripLeft;
import std.typecons : Nullable;
import zcord.api;
import zcord.errors;
import zcord.gateway;
import zcord.json;
import zcord.log;
import zcord.models;
import zcord.rest;
import zcord.snowflake;

// ---------------------------------------------------------------- workers

/// Fixed pool of threads that run user handlers, so a slow handler can never
/// block the gateway heartbeat.
private class WorkerPool
{
    private Mutex mtx;
    private Condition cond;
    private void delegate()[] queue;
    private Thread[] threads;
    private bool stopping;
    private Logger logger;
    size_t maxQueue = 10_000;

    this(size_t n, Logger logger)
    {
        this.logger = logger;
        mtx = new Mutex;
        cond = new Condition(mtx);
        foreach (i; 0 .. (n < 1 ? 1 : n))
        {
            auto t = new Thread(&loop);
            t.isDaemon = true;
            t.start();
            threads ~= t;
        }
    }

    void submit(void delegate() job)
    {
        synchronized (mtx)
        {
            if (queue.length >= maxQueue)
            {
                logger.warn("handler queue is full, dropping an event");
                return;
            }
            queue ~= job;
            cond.notify();
        }
    }

    private void loop()
    {
        while (true)
        {
            void delegate() job;
            synchronized (mtx)
            {
                while (queue.length == 0 && !stopping)
                    cond.wait();
                if (queue.length == 0 && stopping)
                    return;
                job = queue[0];
                queue = queue[1 .. $];
            }
            try
                job();
            catch (Throwable t)
            {
                logger.error("unhandled error in event handler: " ~ t.toString);
            }
        }
    }

    /// Finish queued work and join the threads.
    void shutdown()
    {
        synchronized (mtx)
        {
            stopping = true;
            cond.notifyAll();
        }
        foreach (t; threads)
            t.join(false);
    }
}

// ----------------------------------------------------------------- contexts

/// Handed to slash command, component, modal and autocomplete handlers.
class InteractionContext
{
    Interaction interaction;
    Api api;
    Client client;
    private bool _responded;
    private bool _deferred;
    private Snowflake _firstFollowupId;

    this(Client c, Interaction i)
    {
        client = c;
        api = c.api;
        interaction = i;
    }

    /// Slash command name (empty for components).
    @property string commandName() const
    {
        return interaction.data.name;
    }

    /// Custom id of the button / select / modal that triggered this.
    @property string customId() const
    {
        return interaction.data.customId;
    }

    @property User user() const
    {
        return interaction.invoker;
    }

    @property Snowflake guildId() const
    {
        return interaction.guildId;
    }

    @property Snowflake channelId() const
    {
        return interaction.channelId;
    }

    @property bool inGuild() const
    {
        return !interaction.guildId.isNone;
    }

    /// Selected values of a select menu.
    @property const(string[]) values() const
    {
        return interaction.data.values;
    }

    @property bool responded() const
    {
        return _responded;
    }

    /// Value of a slash command option, or `fallback` if it was not given.
    T option(T)(string name, T fallback = T.init)
    {
        return optionValue!T(interaction.data.options, name, fallback);
    }

    /// Name of the sub-command that was used, if any.
    @property string subcommand() const
    {
        foreach (o; interaction.data.options)
            if (o.type == ApplicationCommandOptionType.subCommand)
                return o.name;
            else if (o.type == ApplicationCommandOptionType.subCommandGroup)
                foreach (s; o.options)
                    return o.name ~ " " ~ s.name;
        return "";
    }

    /// Text typed into a modal field.
    string modalValue(string fieldCustomId) const
    {
        foreach (row; interaction.data.components)
            foreach (c; row.components)
                if (c.customId == fieldCustomId)
                    return c.value;
        return "";
    }

    /// The text the user is typing in an autocomplete option.
    @property string focusedValue()
    {
        string r;
        void walk(InteractionOption[] os)
        {
            foreach (o; os)
            {
                if (o.focused && o.value.type == JSONType.string)
                    r = o.value.str;
                walk(o.options);
            }
        }

        walk(interaction.data.options);
        return r;
    }

    /// Reply to the interaction. The first call answers it; later calls become follow-ups.
    void reply(string content, bool ephemeral = false)
    {
        reply(MessageCreate(content), ephemeral);
    }

    /// ditto
    void reply(MessageCreate m, bool ephemeral = false)
    {
        if (_deferred && !_firstFollowupId.value && !_responded)
        {
            // Fill in the "thinking..." placeholder.
            api.editOriginalResponse(interaction.applicationId, interaction.token, m);
            _responded = true;
            return;
        }
        if (_responded)
        {
            api.followup(interaction.applicationId, interaction.token, m, ephemeral);
            return;
        }
        api.interactionMessage(interaction.id, interaction.token, m, ephemeral);
        _responded = true;
    }

    /// Show "thinking..." while you do slow work, then call `reply` or `editReply`.
    void defer(bool ephemeral = false)
    {
        JSONValue d = parseJSON("{}");
        if (ephemeral)
            d["flags"] = messageFlagEphemeral;
        api.interactionResponse(interaction.id, interaction.token,
                InteractionCallbackType.deferredChannelMessageWithSource, d);
        _deferred = true;
    }

    /// Acknowledge a component click without changing anything.
    void deferUpdate()
    {
        api.interactionResponse(interaction.id, interaction.token, InteractionCallbackType.deferredUpdateMessage);
        _responded = true;
    }

    /// Replace the message a component was attached to.
    void update(MessageCreate m)
    {
        api.interactionMessage(interaction.id, interaction.token, m, false, InteractionCallbackType.updateMessage);
        _responded = true;
    }

    /// Change the reply you already sent.
    Message editReply(MessageCreate m)
    {
        return api.editOriginalResponse(interaction.applicationId, interaction.token, m);
    }

    Message editReply(string content)
    {
        return editReply(MessageCreate(content));
    }

    void deleteReply()
    {
        api.deleteOriginalResponse(interaction.applicationId, interaction.token);
    }

    /// Send an additional message.
    Message followup(MessageCreate m, bool ephemeral = false)
    {
        return api.followup(interaction.applicationId, interaction.token, m, ephemeral);
    }

    Message followup(string content, bool ephemeral = false)
    {
        return followup(MessageCreate(content), ephemeral);
    }

    /// Pop up a form. `fields` are text inputs, one per row.
    void showModal(string customId, string title, Component[] fields)
    {
        JSONValue d = parseJSON("{}");
        d["custom_id"] = customId;
        d["title"] = title;
        Component[] rows;
        foreach (f; fields)
            rows ~= Component.row(f);
        d["components"] = toJson(rows);
        api.interactionResponse(interaction.id, interaction.token, InteractionCallbackType.modal, d);
        _responded = true;
    }

    /// Answer an autocomplete request (max 25 choices).
    void autocompleteResult(CommandChoice[] choices)
    {
        if (choices.length > 25)
            choices = choices[0 .. 25];
        JSONValue d = parseJSON("{}");
        d["choices"] = toJson(choices);
        api.interactionResponse(interaction.id, interaction.token,
                InteractionCallbackType.applicationCommandAutocompleteResult, d);
        _responded = true;
    }
}

/// Handed to prefix command handlers.
class MessageContext
{
    Message message;
    Api api;
    Client client;
    /// Arguments after the command name, split on whitespace (quotes group words).
    string[] args;
    /// Everything after the command name, untouched.
    string rest;
    string commandName;

    this(Client c, Message m)
    {
        client = c;
        api = c.api;
        message = m;
    }

    @property User author() const
    {
        return message.author;
    }

    /// Send into the same channel.
    Message send(string content)
    {
        return api.sendMessage(message.channelId, content);
    }

    Message send(MessageCreate m)
    {
        return api.sendMessage(message.channelId, m);
    }

    /// Reply to the triggering message without pinging the author.
    Message reply(string content, bool ping = false)
    {
        auto m = MessageCreate(content);
        m.replyTo(message, ping);
        return api.sendMessage(message.channelId, m);
    }

    Message reply(MessageCreate m, bool ping = false)
    {
        m.replyTo(message, ping);
        return api.sendMessage(message.channelId, m);
    }

    void react(string emoji)
    {
        api.addReaction(message.channelId, message.id, emoji);
    }
}

/// Split a command line into words. Double quotes group words: `ban "some user" spam`.
string[] splitArgs(string s) pure @safe
{
    string[] out_;
    string cur;
    bool inQuote, have;
    foreach (c; s)
    {
        if (c == '"')
        {
            inQuote = !inQuote;
            have = true;
        }
        else if (!inQuote && (c == ' ' || c == '\t' || c == '\n'))
        {
            if (have)
                out_ ~= cur;
            cur = "";
            have = false;
        }
        else
        {
            cur ~= c;
            have = true;
        }
    }
    if (have)
        out_ ~= cur;
    return out_;
}

@safe pure unittest
{
    assert(splitArgs("a  b c") == ["a", "b", "c"]);
    assert(splitArgs(`ban "some user" spam`) == ["ban", "some user", "spam"]);
    assert(splitArgs("") == []);
    assert(splitArgs(`""`) == [""]);
}

alias SlashHandler = void delegate(InteractionContext);
alias ComponentHandler = void delegate(InteractionContext);
alias PrefixHandler = void delegate(MessageContext);
alias AutocompleteHandler = CommandChoice[] delegate(InteractionContext);

// ------------------------------------------------------------------ client

/// A Discord bot connection.
///
/// ---
/// auto bot = new Client(token, Intents.guilds | Intents.guildMessages | Intents.messageContent);
/// bot.slash("ping", "Check latency", (ctx) { ctx.reply("Pong!"); });
/// bot.onMessage = (Message m) { if (m.content == "hi") bot.api.sendMessage(m.channelId, "hello!"); };
/// bot.run();
/// ---
class Client
{
    /// REST access.
    Api api;
    /// The logger used by the whole stack. Set `logger.level` to see more.
    Logger logger;
    /// Gateway intents requested at connect time.
    uint intents;
    /// Command prefix for `prefixCommand`s, or empty to disable them.
    string prefix;
    /// Register slash commands automatically once connected.
    bool autoSyncCommands = true;
    /// Register commands to this guild only (instant) instead of globally.
    Snowflake devGuild;
    /// Number of threads running your event handlers. 1 keeps events strictly in order.
    size_t handlerThreads = 4;
    /// Ignore messages from bots (including yourself) for `onMessage` and prefix commands.
    bool ignoreBots = true;
    /// Handle SIGINT / SIGTERM by shutting down cleanly (POSIX).
    bool handleSignals = true;

    // typed event handlers; each may be left null
    void delegate(Ready) onReady;
    void delegate(Message) onMessage;
    void delegate(JSONValue) onMessageUpdate; /// raw payload (edits are often partial)
    void delegate(MessageDelete) onMessageDelete;
    void delegate(ReactionEvent) onReactionAdd;
    void delegate(ReactionEvent) onReactionRemove;
    void delegate(Guild) onGuildCreate;
    void delegate(Guild) onGuildUpdate;
    void delegate(Snowflake) onGuildDelete;
    void delegate(Member) onMemberAdd;
    void delegate(GuildMemberRemove) onMemberRemove;
    void delegate(Channel) onChannelCreate;
    void delegate(Channel) onChannelDelete;
    void delegate(TypingStart) onTyping;
    void delegate(Interaction) onInteraction; /// every interaction, before routing
    void delegate(string, JSONValue) onRaw; /// every dispatch, by event name
    /// Called when a handler throws.
    void delegate(Throwable) onError;

    private Gateway gateway;
    private WorkerPool pool;
    private Mutex cacheMtx;
    private Guild[Snowflake] guildCache;
    private Channel[Snowflake] channelCache;
    private User _self;
    private Snowflake _appId;
    private bool commandsSynced;

    private SlashCommand[] slashDefs;
    private SlashHandler[string] slashHandlers;
    private ComponentHandler[string] componentHandlers;
    private ComponentHandler[string] modalHandlers;
    private AutocompleteHandler[string] autocompleteHandlers;
    private PrefixHandler[string] prefixHandlers;

    this(string token, uint intents)
    {
        this.logger = new Logger;
        this.intents = intents;
        this.api = new Api(token);
        this.cacheMtx = new Mutex;
        this.gateway = new Gateway(token, intents, logger);
        gateway.onDispatch = &handleDispatch;
    }

    this(string token, Intents intents)
    {
        this(token, cast(uint) intents);
    }

    // ------------------------------------------------------- registration

    /// Register a slash command. Option definitions are optional.
    void slash(string name, string description, SlashHandler handler, CommandOption[] options = null)
    {
        SlashCommand c;
        c.name = name;
        c.description = description;
        c.options = options;
        slash(c, handler);
    }

    /// Register a fully specified slash command.
    void slash(SlashCommand def, SlashHandler handler)
    {
        slashDefs ~= def;
        slashHandlers[def.name] = handler;
    }

    /// Handle clicks on buttons / select menus with this `custom_id`.
    void component(string customId, ComponentHandler handler)
    {
        componentHandlers[customId] = handler;
    }

    /// Handle submissions of the modal with this `custom_id`.
    void modal(string customId, ComponentHandler handler)
    {
        modalHandlers[customId] = handler;
    }

    /// Provide choices for an autocomplete option: `"command"` or `"command.option"`.
    void autocomplete(string key, AutocompleteHandler handler)
    {
        autocompleteHandlers[key] = handler;
    }

    /// Register a text command like `!ping`. Needs `prefix` set and the message content intent.
    void prefixCommand(string name, PrefixHandler handler)
    {
        prefixHandlers[name.toLower] = handler;
    }

    // ------------------------------------------------------------- queries

    /// The bot's own user (valid after ready).
    @property User self()
    {
        synchronized (cacheMtx)
            return _self;
    }

    @property Snowflake applicationId()
    {
        synchronized (cacheMtx)
            return _appId;
    }

    /// Gateway heartbeat latency in ms, or -1.
    @property long latencyMs() const
    {
        return gateway.latencyMs;
    }

    /// Cached guild, if we have seen it.
    Nullable!Guild guild(Snowflake id)
    {
        synchronized (cacheMtx)
        {
            if (auto g = id in guildCache)
                return Nullable!Guild(*g);
        }
        return Nullable!Guild.init;
    }

    Guild[] guilds()
    {
        synchronized (cacheMtx)
            return guildCache.values;
    }

    Nullable!Channel channel(Snowflake id)
    {
        synchronized (cacheMtx)
        {
            if (auto c = id in channelCache)
                return Nullable!Channel(*c);
        }
        return Nullable!Channel.init;
    }

    /// Set the bot's presence: status is online / idle / dnd / invisible.
    void setPresence(string status, string activity = "", int activityType = 0)
    {
        gateway.setPresence(status, activity, activityType);
    }

    /// Raw gateway access (shard id/count, custom opcodes).
    @property Gateway gw()
    {
        return gateway;
    }

    // ---------------------------------------------------------------- run

    /// Connect and block until `stop()` or a fatal error (bad token, bad intents).
    void run()
    {
        pool = new WorkerPool(handlerThreads, logger);
        gateway.shardCount = gateway.shardCount; // keep any user set shard values
        installSignals();
        try
            gateway.run();
        finally
        {
            pool.shutdown();
        }
    }

    /// Disconnect and make `run()` return. Safe from any thread.
    void stop()
    {
        gateway.stop();
    }

    // ----------------------------------------------------------- dispatch

    private void submit(void delegate() job)
    {
        if (pool is null)
        {
            job();
            return;
        }
        pool.submit(() {
            try
                job();
            catch (Throwable t)
            {
                logger.error("handler failed: " ~ t.msg);
                if (onError !is null)
                    onError(t);
            }
        });
    }

    private void handleDispatch(string name, JSONValue d)
    {
        // Cache maintenance happens inline so it stays in order.
        try
            updateCache(name, d);
        catch (Exception e)
            logger.warn("cache update for " ~ name ~ " failed: " ~ e.msg);

        if (onRaw !is null)
        {
            auto cb = onRaw;
            submit(() { cb(name, d); });
        }

        try
            route(name, d);
        catch (Exception e)
            logger.warn("could not process " ~ name ~ ": " ~ e.msg);
    }

    private void route(string name, JSONValue d)
    {
        switch (name)
        {
        case "READY":
            auto r = fromJson!Ready(d);
            foreach (g; d.member("guilds").array)
                r.guildIds ~= Snowflake.parse(g.member("id").str);
            if (onReady !is null)
            {
                auto cb = onReady;
                submit(() { cb(r); });
            }
            break;

        case "MESSAGE_CREATE":
            auto m = fromJson!Message(d);
            if (!m.member.isNull && !m.guildId.isNone)
            {
                auto mm = m.member.get;
                mm.guildId = m.guildId;
                mm.user = m.author;
                m.member = mm;
            }
            if (onMessage !is null)
            {
                if (!(ignoreBots && m.author.bot))
                {
                    auto cb = onMessage;
                    submit(() { cb(m); });
                }
            }
            if (prefix.length && prefixHandlers.length && !(ignoreBots && m.author.bot))
                submit(() { runPrefix(m); });
            break;

        case "MESSAGE_UPDATE":
            if (onMessageUpdate !is null)
            {
                auto cb = onMessageUpdate;
                submit(() { cb(d); });
            }
            break;

        case "MESSAGE_DELETE":
            if (onMessageDelete !is null)
            {
                auto e = fromJson!MessageDelete(d);
                auto cb = onMessageDelete;
                submit(() { cb(e); });
            }
            break;

        case "MESSAGE_REACTION_ADD":
            if (onReactionAdd !is null)
            {
                auto e = fromJson!ReactionEvent(d);
                auto cb = onReactionAdd;
                submit(() { cb(e); });
            }
            break;

        case "MESSAGE_REACTION_REMOVE":
            if (onReactionRemove !is null)
            {
                auto e = fromJson!ReactionEvent(d);
                auto cb = onReactionRemove;
                submit(() { cb(e); });
            }
            break;

        case "GUILD_CREATE":
            if (onGuildCreate !is null)
            {
                auto g = fromJson!Guild(d);
                auto cb = onGuildCreate;
                submit(() { cb(g); });
            }
            break;

        case "GUILD_UPDATE":
            if (onGuildUpdate !is null)
            {
                auto g = fromJson!Guild(d);
                auto cb = onGuildUpdate;
                submit(() { cb(g); });
            }
            break;

        case "GUILD_DELETE":
            if (onGuildDelete !is null)
            {
                auto id = Snowflake.parse(d.member("id").str);
                auto cb = onGuildDelete;
                submit(() { cb(id); });
            }
            break;

        case "GUILD_MEMBER_ADD":
            if (onMemberAdd !is null)
            {
                auto m = fromJson!Member(d);
                m.guildId = Snowflake.parse(d.member("guild_id").str);
                auto cb = onMemberAdd;
                submit(() { cb(m); });
            }
            break;

        case "GUILD_MEMBER_REMOVE":
            if (onMemberRemove !is null)
            {
                auto e = fromJson!GuildMemberRemove(d);
                auto cb = onMemberRemove;
                submit(() { cb(e); });
            }
            break;

        case "CHANNEL_CREATE":
            if (onChannelCreate !is null)
            {
                auto c = fromJson!Channel(d);
                auto cb = onChannelCreate;
                submit(() { cb(c); });
            }
            break;

        case "CHANNEL_DELETE":
            if (onChannelDelete !is null)
            {
                auto c = fromJson!Channel(d);
                auto cb = onChannelDelete;
                submit(() { cb(c); });
            }
            break;

        case "TYPING_START":
            if (onTyping !is null)
            {
                auto e = fromJson!TypingStart(d);
                auto cb = onTyping;
                submit(() { cb(e); });
            }
            break;

        case "INTERACTION_CREATE":
            auto i = fromJson!Interaction(d);
            if (!i.member.isNull)
            {
                auto mm = i.member.get;
                mm.guildId = i.guildId;
                i.member = mm;
            }
            submit(() { handleInteraction(i); });
            break;

        default:
            break;
        }
    }

    private void updateCache(string name, JSONValue d)
    {
        switch (name)
        {
        case "READY":
            synchronized (cacheMtx)
            {
                _self = fromJson!User(d.member("user"));
                _appId = Snowflake.parse(d.member("application").member("id").str);
            }
            maybeSyncCommands();
            break;
        case "GUILD_CREATE":
        case "GUILD_UPDATE":
            auto g = fromJson!Guild(d);
            // Channels and threads inside GUILD_CREATE have no guild_id of their own.
            foreach (ref c; g.channels)
                c.guildId = g.id;
            synchronized (cacheMtx)
            {
                guildCache[g.id] = g;
                foreach (c; g.channels)
                    channelCache[c.id] = c;
            }
            break;
        case "GUILD_DELETE":
            auto id = Snowflake.parse(d.member("id").str);
            // `unavailable: true` is an outage, not a kick; keep the data then.
            if (d.member("unavailable").type != JSONType.true_)
                synchronized (cacheMtx)
                {
                    if (auto g = id in guildCache)
                        foreach (c; g.channels)
                            channelCache.remove(c.id);
                    guildCache.remove(id);
                }
            break;
        case "CHANNEL_CREATE":
        case "CHANNEL_UPDATE":
            auto c = fromJson!Channel(d);
            synchronized (cacheMtx)
            {
                channelCache[c.id] = c;
                if (auto g = c.guildId in guildCache)
                {
                    bool found;
                    foreach (ref gc; g.channels)
                        if (gc.id == c.id)
                        {
                            gc = c;
                            found = true;
                        }
                    if (!found)
                        g.channels ~= c;
                }
            }
            break;
        case "CHANNEL_DELETE":
            auto c = fromJson!Channel(d);
            synchronized (cacheMtx)
            {
                channelCache.remove(c.id);
                if (auto g = c.guildId in guildCache)
                {
                    Channel[] keep;
                    foreach (gc; g.channels)
                        if (gc.id != c.id)
                            keep ~= gc;
                    g.channels = keep;
                }
            }
            break;
        case "GUILD_ROLE_CREATE":
        case "GUILD_ROLE_UPDATE":
            auto gid = Snowflake.parse(d.member("guild_id").str);
            auto r = fromJson!Role(d.member("role"));
            synchronized (cacheMtx)
                if (auto g = gid in guildCache)
                {
                    bool found;
                    foreach (ref gr; g.roles)
                        if (gr.id == r.id)
                        {
                            gr = r;
                            found = true;
                        }
                    if (!found)
                        g.roles ~= r;
                }
            break;
        case "GUILD_ROLE_DELETE":
            auto gid = Snowflake.parse(d.member("guild_id").str);
            auto rid = Snowflake.parse(d.member("role_id").str);
            synchronized (cacheMtx)
                if (auto g = gid in guildCache)
                {
                    Role[] keep;
                    foreach (gr; g.roles)
                        if (gr.id != rid)
                            keep ~= gr;
                    g.roles = keep;
                }
            break;
        default:
            break;
        }
    }

    // ------------------------------------------------------- slash commands

    private void maybeSyncCommands()
    {
        if (!autoSyncCommands || slashDefs.length == 0 || commandsSynced)
            return;
        commandsSynced = true;
        submit(() { syncCommands(); });
    }

    /// Push the registered slash commands to Discord now (replaces all existing ones).
    void syncCommands()
    {
        auto app = applicationId;
        if (app.isNone)
            throw new DiscordException("syncCommands needs a ready client");
        if (!devGuild.isNone)
        {
            api.registerGuildCommands(app, devGuild, slashDefs);
            logger.info("registered " ~ slashDefs.length.to!string ~ " commands in guild " ~ devGuild.toString);
        }
        else
        {
            api.registerGlobalCommands(app, slashDefs);
            logger.info("registered " ~ slashDefs.length.to!string ~ " global commands");
        }
    }

    private void handleInteraction(Interaction i)
    {
        if (onInteraction !is null)
            onInteraction(i);

        auto ctx = new InteractionContext(this, i);
        try
        {
            final switch (i.type)
            {
            case InteractionType.ping:
                break;
            case InteractionType.applicationCommand:
                if (auto h = i.data.name in slashHandlers)
                    (*h)(ctx);
                else
                    logger.debug_("no handler for command /" ~ i.data.name);
                break;
            case InteractionType.messageComponent:
                if (auto h = i.data.customId in componentHandlers)
                    (*h)(ctx);
                else
                    logger.debug_("no handler for component " ~ i.data.customId);
                break;
            case InteractionType.modalSubmit:
                if (auto h = i.data.customId in modalHandlers)
                    (*h)(ctx);
                else
                    logger.debug_("no handler for modal " ~ i.data.customId);
                break;
            case InteractionType.applicationCommandAutocomplete:
                AutocompleteHandler h;
                string focusedName;
                void find(InteractionOption[] os)
                {
                    foreach (o; os)
                    {
                        if (o.focused)
                            focusedName = o.name;
                        find(o.options);
                    }
                }

                find(i.data.options);
                if (auto p = (i.data.name ~ "." ~ focusedName) in autocompleteHandlers)
                    h = *p;
                else if (auto p = i.data.name in autocompleteHandlers)
                    h = *p;
                if (h !is null)
                    ctx.autocompleteResult(h(ctx));
                break;
            }
        }
        catch (Throwable t)
        {
            logger.error("interaction handler failed: " ~ t.msg);
            if (onError !is null)
                onError(t);
            // Don't leave the user staring at "This interaction failed".
            if (!ctx.responded && !ctx._deferred && i.type != InteractionType.applicationCommandAutocomplete)
            {
                try
                    ctx.reply("Something went wrong running that.", true);
                catch (Exception)
                {
                }
            }
        }
    }

    // ------------------------------------------------------- prefix commands

    private void runPrefix(Message m)
    {
        auto text = m.content;
        if (!text.startsWith(prefix))
            return;
        text = text[prefix.length .. $].stripLeft;
        if (!text.length)
            return;
        auto sp = text.indexOf(' ');
        auto nl = text.indexOf('\n');
        if (nl >= 0 && (sp < 0 || nl < sp))
            sp = nl;
        immutable cmdName = (sp < 0 ? text : text[0 .. sp]).toLower;
        auto h = cmdName in prefixHandlers;
        if (h is null)
            return;
        auto ctx = new MessageContext(this, m);
        ctx.commandName = cmdName;
        ctx.rest = sp < 0 ? "" : text[sp + 1 .. $].strip;
        ctx.args = splitArgs(ctx.rest);
        try
            (*h)(ctx);
        catch (Throwable t)
        {
            logger.error("command " ~ cmdName ~ " failed: " ~ t.msg);
            if (onError !is null)
                onError(t);
        }
    }

    // --------------------------------------------------------------- signals

    private void installSignals()
    {
        if (!handleSignals)
            return;
        version (Posix)
        {
            import core.sys.posix.signal : signal, SIGINT, SIGTERM;

            sigRequested = false;
            signal(SIGINT, &onSignal);
            signal(SIGTERM, &onSignal);
            auto gw = gateway;
            auto t = new Thread(() {
                while (!gw.isStopped)
                {
                    if (atomicLoad(sigRequested))
                    {
                        gw.stop();
                        return;
                    }
                    Thread.sleep(100.msecs);
                }
            });
            t.isDaemon = true;
            t.start();
        }
    }
}

private shared bool sigRequested;

private extern (C) void onSignal(int) nothrow @nogc
{
    atomicStore(sigRequested, true);
}

// A fake gateway dispatch drives routing, interactions and prefix commands without a network.
unittest
{
    auto c = new Client("tok", Intents.guilds | Intents.guildMessages);
    c.handleSignals = false;
    c.prefix = "!";
    c.api.rest.transport = delegate RestResponse(string method, string url, string[string] h,
            const(ubyte)[] b, bool hb) {
        return RestResponse(200, `{"id":"1","channel_id":"2"}`, null);
    };

    string[] seen;
    c.onReady = (Ready r) { seen ~= "ready:" ~ r.user.username ~ ":" ~ r.guildIds.length.to!string; };
    c.onMessage = (Message m) { seen ~= "msg:" ~ m.content; };
    c.prefixCommand("echo", (MessageContext ctx) { seen ~= "echo:" ~ ctx.args.length.to!string ~ ":" ~ ctx.rest; });
    c.slash("ping", "pong", (InteractionContext ctx) {
        seen ~= "slash:" ~ ctx.commandName ~ ":" ~ ctx.option!int("n", -1).to!string;
    });
    c.component("btn", (InteractionContext ctx) { seen ~= "btn:" ~ ctx.user.username; });
    c.autoSyncCommands = false;

    c.handleDispatch("READY", parseJSON(`{"user":{"id":"10","username":"bot"},"application":{"id":"77"},
        "guilds":[{"id":"1"},{"id":"2"}],"session_id":"s"}`));
    assert(c.self.username == "bot" && c.applicationId.value == 77);

    c.handleDispatch("MESSAGE_CREATE", parseJSON(`{"id":"5","channel_id":"2","content":"!echo a \"b c\" d",
        "author":{"id":"3","username":"human"}}`));
    c.handleDispatch("MESSAGE_CREATE", parseJSON(`{"id":"6","channel_id":"2","content":"!echo x",
        "author":{"id":"4","username":"robot","bot":true}}`));

    c.handleDispatch("INTERACTION_CREATE", parseJSON(`{"id":"9","application_id":"77","type":2,"token":"t",
        "data":{"name":"ping","options":[{"name":"n","type":4,"value":3}]},
        "user":{"id":"3","username":"human"}}`));
    c.handleDispatch("INTERACTION_CREATE", parseJSON(`{"id":"10","application_id":"77","type":3,"token":"t",
        "data":{"custom_id":"btn","component_type":2},"user":{"id":"3","username":"human"}}`));

    assert(seen == ["ready:bot:2", "msg:!echo a \"b c\" d", "echo:3:a \"b c\" d", "slash:ping:3", "btn:human"], seen.to!string);

    // Guild and channel cache.
    c.handleDispatch("GUILD_CREATE", parseJSON(`{"id":"1","name":"G","channels":[{"id":"20","type":0,"name":"general"}],
        "roles":[{"id":"1","name":"@everyone"}]}`));
    assert(c.guild(Snowflake(1)).get.name == "G");
    assert(c.channel(Snowflake(20)).get.guildId.value == 1);
    c.handleDispatch("CHANNEL_CREATE", parseJSON(`{"id":"21","type":0,"guild_id":"1","name":"new"}`));
    assert(c.guild(Snowflake(1)).get.channels.length == 2);
    c.handleDispatch("CHANNEL_DELETE", parseJSON(`{"id":"20","type":0,"guild_id":"1"}`));
    assert(c.guild(Snowflake(1)).get.channels.length == 1 && c.channel(Snowflake(20)).isNull);
    c.handleDispatch("GUILD_DELETE", parseJSON(`{"id":"1","unavailable":true}`));
    assert(!c.guild(Snowflake(1)).isNull); // outage keeps the cache
    c.handleDispatch("GUILD_DELETE", parseJSON(`{"id":"1"}`));
    assert(c.guild(Snowflake(1)).isNull);
}
