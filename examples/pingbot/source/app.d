/// A small bot showing most of zcord.
///
///   export DISCORD_TOKEN=...      # from the Discord developer portal
///   export DEV_GUILD=123456789    # optional: instant command updates in one server
///   dub run
///
/// Invite it with the `bot` and `applications.commands` scopes. `!` commands
/// need the "Message Content Intent" switched on in the developer portal.
module app;

import std.conv : to;
import std.process : environment;
import std.stdio : stderr, writeln;
import zcord;

int main()
{
    immutable token = environment.get("DISCORD_TOKEN", "");
    if (!token.length)
    {
        stderr.writeln("Set DISCORD_TOKEN first.");
        return 2;
    }

    auto bot = new Client(token, Intents.guilds | Intents.guildMessages | Intents.messageContent);
    bot.prefix = "!";
    bot.logger.level = LogLevel.info;
    if (auto g = environment.get("DEV_GUILD", ""))
        bot.devGuild = Snowflake.parse(g);

    bot.onReady = (Ready r) {
        writeln("Logged in as ", r.user.displayName, " in ", r.guildIds.length, " servers");
        bot.setPresence("online", "with D", 0);
    };

    // ---- slash commands -------------------------------------------------

    bot.slash("ping", "Check that the bot is alive", (InteractionContext ctx) {
        ctx.reply("Pong! Gateway latency: " ~ bot.latencyMs.to!string ~ " ms");
    });

    bot.slash("hello", "Say hello to someone", (InteractionContext ctx) {
        auto who = ctx.option!Snowflake("user", ctx.user.id);
        ctx.reply("Hello <@" ~ who.toString ~ ">!", false);
    }, [
        CommandOption.make(ApplicationCommandOptionType.user, "user", "Who to greet")
    ]);

    bot.slash("about", "About this bot", (InteractionContext ctx) {
        auto e = Embed().setTitle("pingbot").setDescription("Built with zcord, a Discord library for D.")
            .setColor(0x5865F2).addField("Servers", bot.guilds.length.to!string, true)
            .addField("Latency", bot.latencyMs.to!string ~ " ms", true).setTimestampNow();
        MessageCreate m;
        m.addEmbed(e);
        ctx.reply(m);
    });

    bot.slash("vote", "Start a tiny poll", (InteractionContext ctx) {
        MessageCreate m = MessageCreate(ctx.option!string("question", "Pizza?"));
        m.addRow(Component.button("Yes", "vote_yes", ButtonStyle.success),
            Component.button("No", "vote_no", ButtonStyle.danger),
            Component.linkButton("About zcord", "https://github.com/zenvyx/zcord"));
        ctx.reply(m);
    }, [
        CommandOption.make(ApplicationCommandOptionType.string_, "question", "What to ask", true)
    ]);

    bot.slash("feedback", "Send the developers a note", (InteractionContext ctx) {
        ctx.showModal("feedback_form", "Feedback", [
            Component.textInput("text", "What do you think?", true)
        ]);
    });

    // ---- components and modals -----------------------------------------

    bot.component("vote_yes", (InteractionContext ctx) {
        ctx.reply(ctx.user.displayName ~ " voted yes", true);
    });
    bot.component("vote_no", (InteractionContext ctx) {
        ctx.reply(ctx.user.displayName ~ " voted no", true);
    });
    bot.modal("feedback_form", (InteractionContext ctx) {
        writeln("Feedback from ", ctx.user.username, ": ", ctx.modalValue("text"));
        ctx.reply("Thanks for the feedback!", true);
    });

    // ---- classic prefix commands ---------------------------------------

    bot.prefixCommand("ping", (MessageContext ctx) { ctx.reply("pong"); });
    bot.prefixCommand("echo", (MessageContext ctx) {
        ctx.send(ctx.rest.length ? ctx.rest : "(nothing to echo)");
    });
    bot.prefixCommand("avatar", (MessageContext ctx) { ctx.reply(ctx.author.avatarUrl(512)); });

    // ---- plain events --------------------------------------------------

    bot.onMemberAdd = (Member m) {
        writeln("New member: ", m.user.username);
    };

    try
        bot.run(); // Ctrl-C stops it cleanly
    catch (GatewayFatalException e)
    {
        stderr.writeln("Cannot stay connected: ", e.msg);
        return 1;
    }
    return 0;
}
