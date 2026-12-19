/// Typed Discord objects, intents, permissions and builders.
module zcord.models;

import std.typecons : Nullable;
import std.json : JSONValue, JSONType;
import zcord.snowflake;
import zcord.json;

// ---------------------------------------------------------------- intents

/// Gateway intents. Combine with `|`.
enum Intents : uint
{
    none = 0,
    guilds = 1 << 0,
    guildMembers = 1 << 1, /// privileged
    guildModeration = 1 << 2,
    guildExpressions = 1 << 3,
    guildIntegrations = 1 << 4,
    guildWebhooks = 1 << 5,
    guildInvites = 1 << 6,
    guildVoiceStates = 1 << 7,
    guildPresences = 1 << 8, /// privileged
    guildMessages = 1 << 9,
    guildMessageReactions = 1 << 10,
    guildMessageTyping = 1 << 11,
    directMessages = 1 << 12,
    directMessageReactions = 1 << 13,
    directMessageTyping = 1 << 14,
    messageContent = 1 << 15, /// privileged
    guildScheduledEvents = 1 << 16,
    autoModerationConfiguration = 1 << 20,
    autoModerationExecution = 1 << 21,

    /// Everything that does not need approval in the developer portal.
    nonPrivileged = guilds | guildModeration | guildExpressions | guildIntegrations
        | guildWebhooks | guildInvites | guildVoiceStates | guildMessages
        | guildMessageReactions | guildMessageTyping | directMessages
        | directMessageReactions | directMessageTyping | guildScheduledEvents
        | autoModerationConfiguration | autoModerationExecution,

    /// `nonPrivileged` plus the three privileged intents.
    all = nonPrivileged | guildMembers | guildPresences | messageContent,
}

// ------------------------------------------------------------ permissions

/// Permission bits. Discord sends permissions as decimal strings.
enum Permission : ulong
{
    createInstantInvite = 1UL << 0,
    kickMembers = 1UL << 1,
    banMembers = 1UL << 2,
    administrator = 1UL << 3,
    manageChannels = 1UL << 4,
    manageGuild = 1UL << 5,
    addReactions = 1UL << 6,
    viewAuditLog = 1UL << 7,
    prioritySpeaker = 1UL << 8,
    stream = 1UL << 9,
    viewChannel = 1UL << 10,
    sendMessages = 1UL << 11,
    sendTtsMessages = 1UL << 12,
    manageMessages = 1UL << 13,
    embedLinks = 1UL << 14,
    attachFiles = 1UL << 15,
    readMessageHistory = 1UL << 16,
    mentionEveryone = 1UL << 17,
    useExternalEmojis = 1UL << 18,
    viewGuildInsights = 1UL << 19,
    connect = 1UL << 20,
    speak = 1UL << 21,
    muteMembers = 1UL << 22,
    deafenMembers = 1UL << 23,
    moveMembers = 1UL << 24,
    useVad = 1UL << 25,
    changeNickname = 1UL << 26,
    manageNicknames = 1UL << 27,
    manageRoles = 1UL << 28,
    manageWebhooks = 1UL << 29,
    manageGuildExpressions = 1UL << 30,
    useApplicationCommands = 1UL << 31,
    requestToSpeak = 1UL << 32,
    manageEvents = 1UL << 33,
    manageThreads = 1UL << 34,
    createPublicThreads = 1UL << 35,
    createPrivateThreads = 1UL << 36,
    useExternalStickers = 1UL << 37,
    sendMessagesInThreads = 1UL << 38,
    useEmbeddedActivities = 1UL << 39,
    moderateMembers = 1UL << 40,
}

/// A set of permissions.
struct Permissions
{
    ulong bits;

    this(ulong b) pure nothrow @nogc @safe
    {
        bits = b;
    }

    this(string s) pure @safe
    {
        import std.conv : to;

        bits = s.length ? s.to!ulong : 0;
    }

    /// True if every permission in `p` is set, or the set contains `administrator`.
    bool has(Permission p) const pure nothrow @nogc @safe
    {
        return (bits & Permission.administrator) != 0 || (bits & p) == p;
    }

    Permissions opBinary(string op : "|")(Permission p) const pure nothrow @nogc @safe
    {
        return Permissions(bits | p);
    }

    string toString() const pure @safe
    {
        import std.conv : to;

        return bits.to!string;
    }
}

@safe unittest
{
    auto p = Permissions(Permission.sendMessages | Permission.viewChannel);
    assert(p.has(Permission.sendMessages));
    assert(!p.has(Permission.banMembers));
    assert(Permissions(Permission.administrator).has(Permission.banMembers));
    assert(Permissions("2048").has(Permission.sendMessages));
    assert((Permissions.init | Permission.kickMembers).bits == 2);
}

// ------------------------------------------------------------ core objects

struct User
{
    Snowflake id;
    string username;
    string discriminator;
    string globalName;
    string avatar;
    bool bot;
    bool system;

    /// `@name` style display name.
    string displayName() const pure nothrow @safe
    {
        return globalName.length ? globalName : username;
    }

    /// Text that pings this user.
    string mention() const pure @safe
    {
        return "<@" ~ id.toString ~ ">";
    }

    string avatarUrl(uint size = 256) const @safe
    {
        import std.conv : to;
        import std.algorithm : startsWith;

        if (!avatar.length)
            return "https://cdn.discordapp.com/embed/avatars/" ~ ((id.value >> 22) % 6).to!string ~ ".png";
        immutable ext = avatar.startsWith("a_") ? "gif" : "png";
        return "https://cdn.discordapp.com/avatars/" ~ id.toString ~ "/" ~ avatar ~ "." ~ ext
            ~ "?size=" ~ size.to!string;
    }
}

struct Role
{
    Snowflake id;
    string name;
    uint color;
    bool hoist;
    int position;
    string permissions;
    bool managed;
    bool mentionable;

    Permissions perms() const @safe
    {
        return Permissions(permissions);
    }
}

struct Member
{
    User user;
    string nick;
    Snowflake[] roles;
    string joinedAt;
    bool deaf;
    bool mute;
    string permissions; /// only present on interaction members
    @JsonIgnore Snowflake guildId; /// filled in by the client when known

    Permissions perms() const @safe
    {
        return Permissions(permissions);
    }
}

struct Attachment
{
    Snowflake id;
    string filename;
    string description;
    string contentType;
    uint size;
    string url;
    string proxyUrl;
    Nullable!uint width;
    Nullable!uint height;
}

struct Emoji
{
    Snowflake id;
    string name;
    bool animated;

    /// Form used in REST paths for reactions.
    string forReaction() const @safe
    {
        return id.isNone ? name : name ~ ":" ~ id.toString;
    }

    /// Form used in message content.
    string toString() const @safe
    {
        if (id.isNone)
            return name;
        return (animated ? "<a:" : "<:") ~ name ~ ":" ~ id.toString ~ ">";
    }
}

struct Reaction
{
    uint count;
    bool me;
    Emoji emoji;
}

// ----------------------------------------------------------------- embeds

struct EmbedFooter
{
    string text;
    string iconUrl;
}

struct EmbedMedia
{
    string url;
    Nullable!uint width;
    Nullable!uint height;
}

struct EmbedAuthor
{
    string name;
    string url;
    string iconUrl;
}

struct EmbedField
{
    string name;
    string value;
    @JsonAlways bool inline;
}

/// A rich embed. Build one fluently:
/// ---
/// auto e = Embed().setTitle("Hi").setColor(0x5865F2).addField("a", "b", true);
/// ---
struct Embed
{
    string title;
    string description;
    string url;
    string timestamp;
    Nullable!uint color;
    Nullable!EmbedFooter footer;
    Nullable!EmbedMedia image;
    Nullable!EmbedMedia thumbnail;
    Nullable!EmbedAuthor author;
    EmbedField[] fields;

    ref Embed setTitle(string t) return
    {
        title = t;
        return this;
    }

    ref Embed setDescription(string d) return
    {
        description = d;
        return this;
    }

    ref Embed setUrl(string u) return
    {
        url = u;
        return this;
    }

    ref Embed setColor(uint c) return
    {
        color = c;
        return this;
    }

    ref Embed setTimestampNow() return
    {
        import std.datetime : Clock, UTC;

        timestamp = Clock.currTime(UTC()).toISOExtString;
        return this;
    }

    ref Embed setFooter(string text, string iconUrl = "") return
    {
        footer = EmbedFooter(text, iconUrl);
        return this;
    }

    ref Embed setImage(string u) return
    {
        image = EmbedMedia(u);
        return this;
    }

    ref Embed setThumbnail(string u) return
    {
        thumbnail = EmbedMedia(u);
        return this;
    }

    ref Embed setAuthor(string name, string url = "", string iconUrl = "") return
    {
        author = EmbedAuthor(name, url, iconUrl);
        return this;
    }

    ref Embed addField(string name, string value, bool inline = false) return
    {
        fields ~= EmbedField(name, value, inline);
        return this;
    }
}

// ------------------------------------------------------------- components

enum ComponentType : int
{
    actionRow = 1,
    button = 2,
    stringSelect = 3,
    textInput = 4,
    userSelect = 5,
    roleSelect = 6,
    mentionableSelect = 7,
    channelSelect = 8,
}

enum ButtonStyle : int
{
    primary = 1,
    secondary = 2,
    success = 3,
    danger = 4,
    link = 5,
}

struct SelectOption
{
    string label;
    string value;
    string description;
    @JsonName("default") bool isDefault;
}

/// Button, select menu, text input or action row. One struct covers all of
/// them; use the static helpers to create the right shape.
struct Component
{
    @JsonAlways ComponentType type;
    ButtonStyle style;
    string label;
    string customId;
    string url;
    bool disabled;
    string placeholder;
    SelectOption[] options;
    int minValues;
    int maxValues;
    int minLength;
    int maxLength;
    bool required;
    string value;
    Component[] components; /// children of an action row

    static Component button(string label, string customId, ButtonStyle style = ButtonStyle.primary)
    {
        Component c;
        c.type = ComponentType.button;
        c.label = label;
        c.customId = customId;
        c.style = style;
        return c;
    }

    static Component linkButton(string label, string url)
    {
        Component c;
        c.type = ComponentType.button;
        c.style = ButtonStyle.link;
        c.label = label;
        c.url = url;
        return c;
    }

    static Component select(string customId, SelectOption[] options, string placeholder = "")
    {
        Component c;
        c.type = ComponentType.stringSelect;
        c.customId = customId;
        c.options = options;
        c.placeholder = placeholder;
        return c;
    }

    /// `paragraph` = multi-line.
    static Component textInput(string customId, string label, bool paragraph = false)
    {
        Component c;
        c.type = ComponentType.textInput;
        c.customId = customId;
        c.label = label;
        c.style = cast(ButtonStyle)(paragraph ? 2 : 1); // text input styles: 1 short, 2 paragraph
        return c;
    }

    static Component row(Component[] children...)
    {
        Component c;
        c.type = ComponentType.actionRow;
        c.components = children.dup;
        return c;
    }
}

// -------------------------------------------------------------- messages

enum MessageType : int
{
    default_ = 0,
    reply = 19,
    chatInputCommand = 20,
}

struct MessageReference
{
    Snowflake messageId;
    Snowflake channelId;
    Snowflake guildId;
}

struct Message
{
    Snowflake id;
    Snowflake channelId;
    Snowflake guildId;
    User author;
    Nullable!Member member;
    string content;
    string timestamp;
    string editedTimestamp;
    bool tts;
    bool mentionEveryone;
    User[] mentions;
    Snowflake[] mentionRoles;
    Attachment[] attachments;
    Embed[] embeds;
    Reaction[] reactions;
    bool pinned;
    MessageType type;
    Nullable!MessageReference messageReference;
    Component[] components;

    /// Text that links straight to this message.
    string jumpUrl() const @safe
    {
        return "https://discord.com/channels/" ~ (guildId.isNone ? "@me" : guildId.toString)
            ~ "/" ~ channelId.toString ~ "/" ~ id.toString;
    }

    bool isDm() const pure nothrow @nogc @safe
    {
        return guildId.isNone;
    }
}

/// Mentions Discord may parse out of outgoing content.
struct AllowedMentions
{
    string[] parse;
    Snowflake[] users;
    Snowflake[] roles;
    @JsonAlways bool repliedUser;

    /// No pings at all.
    static AllowedMentions none()
    {
        AllowedMentions a;
        a.parse = [];
        return a;
    }
}

/// Everything you can send in a message. Unset fields are omitted.
struct MessageCreate
{
    string content;
    bool tts;
    Embed[] embeds;
    Component[] components;
    Nullable!MessageReference messageReference;
    Nullable!AllowedMentions allowedMentions;
    Nullable!int flags;
    @JsonIgnore FileUpload[] files;
    @JsonIgnore bool suppressNotifications;

    this(string content)
    {
        this.content = content;
    }

    /// Reply to an existing message.
    ref MessageCreate replyTo(Message m, bool ping = false) return
    {
        messageReference = MessageReference(m.id, m.channelId, m.guildId);
        if (!ping)
        {
            AllowedMentions a;
            a.parse = ["users", "roles"];
            a.repliedUser = false;
            allowedMentions = a;
        }
        return this;
    }

    ref MessageCreate addEmbed(Embed e) return
    {
        embeds ~= e;
        return this;
    }

    ref MessageCreate addRow(Component[] children...) return
    {
        components ~= Component.row(children);
        return this;
    }

    ref MessageCreate attach(string filename, const(ubyte)[] data, string contentType = "application/octet-stream") return
    {
        files ~= FileUpload(filename, data.dup, contentType);
        return this;
    }
}

/// A file to upload with a message.
struct FileUpload
{
    string filename;
    ubyte[] data;
    string contentType = "application/octet-stream";
}

// -------------------------------------------------------------- channels

enum ChannelType : int
{
    guildText = 0,
    dm = 1,
    guildVoice = 2,
    groupDm = 3,
    guildCategory = 4,
    guildAnnouncement = 5,
    announcementThread = 10,
    publicThread = 11,
    privateThread = 12,
    guildStageVoice = 13,
    guildForum = 15,
}

struct Channel
{
    Snowflake id;
    ChannelType type;
    Snowflake guildId;
    string name;
    string topic;
    int position;
    Snowflake parentId;
    bool nsfw;
    Snowflake lastMessageId;

    string mention() const @safe
    {
        return "<#" ~ id.toString ~ ">";
    }
}

struct Guild
{
    Snowflake id;
    string name;
    string icon;
    Snowflake ownerId;
    bool unavailable;
    uint memberCount;
    Role[] roles;
    Channel[] channels;
    Emoji[] emojis;
    string preferredLocale;
}

// ------------------------------------------------------------ interactions

enum InteractionType : int
{
    ping = 1,
    applicationCommand = 2,
    messageComponent = 3,
    applicationCommandAutocomplete = 4,
    modalSubmit = 5,
}

enum InteractionCallbackType : int
{
    pong = 1,
    channelMessageWithSource = 4,
    deferredChannelMessageWithSource = 5,
    deferredUpdateMessage = 6,
    updateMessage = 7,
    applicationCommandAutocompleteResult = 8,
    modal = 9,
}

/// Message flag: only the invoker sees the response.
enum int messageFlagEphemeral = 1 << 6;
/// Message flag: no push or desktop notification.
enum int messageFlagSuppressNotifications = 1 << 12;

enum ApplicationCommandOptionType : int
{
    subCommand = 1,
    subCommandGroup = 2,
    string_ = 3,
    integer = 4,
    boolean = 5,
    user = 6,
    channel = 7,
    role = 8,
    mentionable = 9,
    number = 10,
    attachment = 11,
}

struct CommandChoice
{
    string name;
    JSONValue value;
}

struct CommandOption
{
    @JsonAlways ApplicationCommandOptionType type;
    string name;
    string description;
    bool required;
    CommandChoice[] choices;
    CommandOption[] options;
    bool autocomplete;

    static CommandOption make(ApplicationCommandOptionType t, string name, string description, bool required = false)
    {
        CommandOption o;
        o.type = t;
        o.name = name;
        o.description = description;
        o.required = required;
        return o;
    }
}

/// A slash command definition to register with Discord.
struct SlashCommand
{
    string name;
    string description;
    CommandOption[] options;
    int type = 1; /// 1 = chat input
    string defaultMemberPermissions;
    bool dmPermission = true;
}

/// One resolved option sent along with a slash command invocation.
struct InteractionOption
{
    string name;
    ApplicationCommandOptionType type;
    JSONValue value;
    InteractionOption[] options;
    bool focused;
}

struct InteractionData
{
    Snowflake id;
    string name;
    int type;
    string customId;
    ComponentType componentType;
    string[] values;
    InteractionOption[] options;
    Snowflake targetId;
    JSONValue resolved;
    Component[] components; /// modal submit rows
}

struct Interaction
{
    Snowflake id;
    Snowflake applicationId;
    InteractionType type;
    InteractionData data;
    Snowflake guildId;
    Snowflake channelId;
    Nullable!Member member;
    Nullable!User user;
    string token;
    Nullable!Message message;
    string locale;

    /// The invoking user, whether in a guild or a DM.
    User invoker() const @safe
    {
        if (!member.isNull)
            return member.get.user;
        if (!user.isNull)
            return user.get;
        return User.init;
    }
}

// ----------------------------------------------------- option accessors

/// Find an option by name, searching sub-commands too.
Nullable!InteractionOption findOption(InteractionOption[] opts, string name) @safe
{
    foreach (o; opts)
    {
        if (o.name == name)
            return Nullable!InteractionOption(o);
        auto sub = findOption(o.options, name);
        if (!sub.isNull)
            return sub;
    }
    return Nullable!InteractionOption.init;
}

/// Typed value of a named option, or `fallback` when it was not provided.
T optionValue(T)(InteractionOption[] opts, string name, T fallback = T.init)
{

    auto o = findOption(opts, name);
    if (o.isNull || o.get.value.type == JSONType.null_)
        return fallback;
    return fromJson!T(o.get.value);
}

// ------------------------------------------------------------- gateway bits

struct Ready
{
    int v;
    User user;
    string sessionId;
    string resumeGatewayUrl;
    Snowflake[] guildIds; /// filled from `guilds[].id`
}

struct TypingStart
{
    Snowflake channelId;
    Snowflake guildId;
    Snowflake userId;
    long timestamp;
}

struct ReactionEvent
{
    Snowflake userId;
    Snowflake channelId;
    Snowflake messageId;
    Snowflake guildId;
    Emoji emoji;
}

struct MessageDelete
{
    Snowflake id;
    Snowflake channelId;
    Snowflake guildId;
}

struct GuildMemberRemove
{
    Snowflake guildId;
    User user;
}

version (unittest)
{
    import std.json : parseJSON;
}

unittest
{
    // Message parsing, including nested author and mentions.
    auto m = fromJson!Message(parseJSON(`{
        "id":"1","channel_id":"2","guild_id":"3","content":"hi",
        "author":{"id":"4","username":"zed","global_name":"Zed","bot":false},
        "mentions":[{"id":"5","username":"bob"}],
        "type":19,
        "message_reference":{"message_id":"9","channel_id":"2"}
    }`));
    assert(m.id.value == 1 && m.channelId.value == 2 && m.guildId.value == 3);
    assert(m.author.displayName == "Zed");
    assert(m.mentions.length == 1 && m.mentions[0].mention == "<@5>");
    assert(m.type == MessageType.reply);
    assert(!m.messageReference.isNull && m.messageReference.get.messageId.value == 9);
    assert(m.jumpUrl == "https://discord.com/channels/3/2/1");
}

unittest
{
    // Embeds and components serialise to Discord's wire format.
    auto e = Embed().setTitle("T").setColor(0x5865F2).addField("a", "b");
    auto j = toJson(e);
    assert(j["title"].str == "T");
    assert(j["color"].uinteger == 0x5865F2);
    assert(j["fields"][0]["inline"].type == JSONType.false_); // @JsonAlways

    auto row = Component.row(Component.button("Go", "go_id", ButtonStyle.success),
        Component.linkButton("Docs", "https://example.com"));
    auto rj = toJson(row);
    assert(rj["type"].integer == 1);
    assert(rj["components"][0]["custom_id"].str == "go_id");
    assert(rj["components"][0]["style"].integer == 3);
    assert(rj["components"][1]["url"].str == "https://example.com");
}

unittest
{
    // Reply helper suppresses the reply ping.
    Message orig;
    orig.id = Snowflake(10);
    orig.channelId = Snowflake(20);
    auto mc = MessageCreate("yo");
    mc.replyTo(orig);
    auto j = toJson(mc);
    assert(j["message_reference"]["message_id"].str == "10");
    assert(j["allowed_mentions"]["replied_user"].type == JSONType.false_);
    assert(j["allowed_mentions"]["parse"].array.length == 2);
    assert("files" !in j.object);
}

unittest
{
    // Slash command option lookup, including nested sub-commands.
    auto d = fromJson!InteractionData(parseJSON(`{
        "id":"1","name":"admin","type":1,
        "options":[{"name":"ban","type":1,"options":[
            {"name":"user","type":6,"value":"42"},
            {"name":"days","type":4,"value":7}]}]
    }`));
    assert(optionValue!Snowflake(d.options, "user").value == 42);
    assert(optionValue!int(d.options, "days") == 7);
    assert(optionValue!int(d.options, "missing", -1) == -1);
}
