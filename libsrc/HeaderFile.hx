package;

typedef HeaderFile = {
    var name: String;
    var version: String;
    var rootUrl: String;
    var luabin: String;
    var runtime: String;
    var type: String; // "executable", "minigame", "library" or "plugin"
    // Lua-language projects only: the plugin script (a path inside the package) that
    // Sunaba Studio runs when the package is loaded as a plugin. luabin stays the app's
    // main script. Haxe plugins are compiled from pluginEntrypoint into luabin instead.
    @:optional var pluginEntrypoint: String;
}