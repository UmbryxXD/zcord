/++
    zcord: a lean Discord library for D.

    `import zcord;` brings in everything you normally need.

    ---
    import zcord;
    import std.process : environment;

    void main()
    {
        auto bot = new Client(environment["DISCORD_TOKEN"], Intents.guilds);
        bot.slash("ping", "Check that the bot is alive", (ctx) {
            ctx.reply("Pong! " ~ bot.latencyMs.to!string ~ "ms");
        });
        bot.run();
    }
    ---

    Built by UmbryxXD ~ Zenvyx Development. MIT licensed.
+/
module zcord;

public import zcord.api;
public import zcord.client;
public import zcord.errors;
public import zcord.gateway : Gateway, GatewayOp;
public import zcord.json : fromJson, toJson, JSONValue, JSONType, parseJSON;
public import zcord.log;
public import zcord.models;
public import zcord.rest : RestClient, zcordVersion;
public import zcord.snowflake;
