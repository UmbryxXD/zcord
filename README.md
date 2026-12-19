# zcord

A lean Discord library for [D](https://dlang.org). No DUB dependencies, 

```d
import zcord;
import std.process : environment;

void main()
{
    auto bot = new Client(environment["DISCORD_TOKEN"], Intents.guilds);

    bot.slash("ping", "Check that the bot is alive", (InteractionContext ctx) {
        ctx.reply("Pong! " ~ bot.latencyMs.to!string ~ " ms");
    });

    bot.run();   // Ctrl-C shuts down cleanly
}
```

Built by **UmbryxXD ~ Zenvyx Development**. MIT licensed.

## What you get

- **Gateway v10**: heartbeat with dead-connection detection, identify, resume, automatic reconnect with backoff, correct handling of every close code (a wrong token or missing intent raises `GatewayFatalException` instead of looping forever).
- **REST** with real rate-limit handling: per-route buckets, global limits, `429` retry, `5xx` retry with backoff, audit-log reasons, multipart file uploads.
- **Slash commands** (with options, sub-commands, autocomplete), **buttons**, **select menus**, **modals**, ephemeral replies, deferred replies, follow-ups.
- **Prefix commands** (`!ping`) with quoted arguments.
- **Typed models and events**: messages, members, guilds, channels, roles, embeds (fluent builder), reactions, permissions, snowflakes.
- **Safe threading**: your handlers run on a worker pool, so a slow handler can never stall the heartbeat. Set `handlerThreads = 1` for strictly ordered events.
- **A cache** of guilds, channels and roles, kept up to date from gateway events.
- **Secure by default**: TLS 1.2+, certificate chain and host name are verified.

## Requirements

- A D compiler (LDC or DMD, tested with LDC 1.36 / front end 2.106).
- At run time: `libcurl` (REST) and OpenSSL 1.1 or 3.x (gateway). Both are loaded dynamically, so **building needs no `-dev` packages**. On Debian/Ubuntu: `apt install libcurl4 libssl3`.

## Install

zcord is not on the DUB registry yet. Until it is, add it by path or Git:

```sdl
dependency "zcord" path="../zcord"
```

## Getting a token

1. Create an application at the [Discord developer portal](https://discord.com/developers/applications), add a **Bot**, and copy its token. Treat it like a password.
2. If you want `!` commands or to read message text, enable **Message Content Intent** on the Bot page and request `Intents.messageContent`.
3. Invite it with the `bot` and `applications.commands` scopes.

## Examples

A full bot lives in [`examples/pingbot`](examples/pingbot/source/app.d):

```sh
cd examples/pingbot
DISCORD_TOKEN=... DEV_GUILD=<your server id> dub run
```

`DEV_GUILD` registers slash commands to one server so they appear instantly. Global commands can take up to an hour to show up.

### Messages, embeds and components

```d
auto embed = Embed().setTitle("Hello").setColor(0x5865F2).addField("Servers", "3", true);

MessageCreate m = MessageCreate("Pick one:");
m.addEmbed(embed);
m.addRow(Component.button("Yes", "yes", ButtonStyle.success),
         Component.button("No",  "no",  ButtonStyle.danger));
bot.api.sendMessage(channelId, m);

bot.component("yes", (InteractionContext ctx) { ctx.reply("You said yes", true); });
```

### Events

```d
bot.onReady   = (Ready r)   { writeln("online as ", r.user.username); };
bot.onMessage = (Message m) { if (m.content == "hi") bot.api.sendMessage(m.channelId, "hello"); };
bot.onRaw     = (string name, JSONValue d) { /* any gateway event, untyped */ };
```

### Moderation and REST

```d
bot.api.kick(guildId, userId, "spam");
bot.api.ban(guildId, userId, "raid", 3600);        // also delete the last hour of messages
bot.api.timeoutFor(guildId, userId, 600, "cool off");
bot.api.addRole(guildId, userId, roleId);
```

REST errors throw `HttpException` with `.status` and Discord's `.code` (for example `50013` = missing permissions).

## Known limits

- One `Client` is one gateway connection (one shard). There is no shard manager yet.
- No voice.
- The gateway uses plain JSON, not zlib-stream compression.
- Interactions arrive over the gateway only, not over an HTTP webhook endpoint.
- TLS on Windows loads `libssl-3-x64.dll` and friends, but that path has not been tested.
- Not every REST endpoint has a typed wrapper yet. For the rest, use `bot.api.rest.request("GET", "/some/path")` and read the JSON.
- Models cover the commonly used fields; unknown fields are ignored. Use `onRaw` to see everything.

## License

MIT. Copyright (c) 2026 UmbryxXD ~ Zenvyx Development. See [LICENSE](LICENSE).
