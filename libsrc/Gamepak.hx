package;
import haxe.Json;
import haxe.io.BytesBuffer;
#if lua
import lua.Coroutine;
#end
import haxe.io.Bytes;
import haxe.ds.StringMap;
import sys.io.File;
import sys.FileSystem;
#if lua
#else
import org.msgpack.MsgPack;
#end
#if fizzle
import fizzle.Ast;
#end
class Gamepak {

    public var snbprojPath: String;
    public var projDirPath: String = "";

    public var sprojJson: ProjectFile;

    public var zipOutputPath: String = "";

    public var haxePath: String = "haxe"; // Default path to Haxe compiler

    public var markExecutable: Bool = true; // Whether to mark the output as executable

    public var resourceFormats = [
        ".vscn",
        ".vpfb",
        ".vres",
        ".vchr",
        ".vclt",
        ".vhw",
        ".vdrs",
        ".smdl",
        ".ftd",
    ];

    public function new() {}

    public var chmodder: (String)->Void;

    /**
     * fizzle projects: the type checker's errors and warnings from the last build. A build with
     * errors fails, as a Haxe project's does when Haxe reports errors. Empty for other languages.
     */
    public var diagnostics: Array<GamepakDiagnostic> = [];

    /** Whether the last build found errors in the project's code (see `diagnostics`). */
    public function hasErrors(): Bool {
        for (d in diagnostics) {
            if (d.severity == "error") return true;
        }
        return false;
    }

    /**
     * Reads `#import` URLs whose root is not the project's own (`fz://sunaba.fz`, Sunaba's
     * bindings, which the fizzle runtime library serves): the contents, or null if there is no
     * such file. Hosts that run inside Sunaba set it to read the engine's virtual file system.
     * Without it, such imports are read from disk as they are, which finds nothing.
     */
    public var fizzleUrlReader: Null<String->Null<String>> = null;

    /**
     * The fizzle runtime library on disk (`libraries/fizzle.slib`, or a folder of its files):
     * `fz://` imports are read from it when `fizzleUrlReader` is not set. For hosts outside
     * Sunaba, such as the CLI (`--fizzle-lib`). Reading inside a .slib needs a sys target
     * other than Lua.
     */
    public var fizzleLibrary: Null<String> = null;

    /**
     * fizzle projects: the app compiled to Lua by the last `checkFizzle`, as the Lua chunk the
     * fizzle runtime loads instead of compiling the app when it starts (see `fizzleBundleName`).
     * Null when the check found errors, or for other languages.
     */
    public var fizzleBundle: Null<String> = null;

    /** Where `fizzleBundle` goes in the package: next to the main file, as `Main.fz.lua`. */
    public function fizzleBundleName(): String {
        return this.sprojJson.luabin + ".lua";
    }

    /**
     * Type checks a fizzle project: its main file (`luabin`, in the assets folder) and the files
     * it imports, which is what the fizzle runtime compiles when the app starts. Fills
     * `diagnostics`, prints them, and returns false when there are errors. Also compiles the
     * app to Lua (`fizzleBundle`), so it does not have to be compiled each time it starts.
     *
     * The check is compiled in only when Gamepak is built with `--library fizzle`; without it,
     * fizzle projects are packaged unchecked, and the runtime reports errors when the app starts.
     */
    public function checkFizzle(): Bool {
        diagnostics = [];
        fizzleBundle = null;
        #if fizzle
        var assetsDir: String = sprojJson.scriptdir != null && sprojJson.scriptdir != "" ? sprojJson.scriptdir : sprojJson.assetsdir;
        var assetsPath = (assetsDir != null && assetsDir != "") ? this.projDirPath + "/" + assetsDir : this.projDirPath;
        var entry = assetsPath + "/" + this.sprojJson.luabin;
        Sys.println("Type checking fizzle: " + entry);

        // Read the files the same way as the rest of the build (fizzle's own reader does not
        // know every target Gamepak runs on).
        var oldReader = fizzle.sema.FileIO.reader;
        var urlReader = fizzleUrlReader != null ? fizzleUrlReader : fizzleLibraryReader();
        fizzle.sema.FileIO.reader = (path: String) -> {
            if (urlReader != null && fizzle.sema.Paths.scheme(path) != null) return urlReader(path);
            return (FileSystem.exists(path) && !FileSystem.isDirectory(path)) ? File.getContent(path) : null;
        };
        // `#import "app://lib/Util.fz"`: the project's rootUrl is its assets folder
        var oldRoots = fizzle.sema.FileIO.urlRoots;
        fizzle.sema.FileIO.urlRoots = new Map();
        if (this.sprojJson.rootUrl != null && this.sprojJson.rootUrl != "")
            fizzle.sema.FileIO.urlRoots.set(this.sprojJson.rootUrl, assetsPath);
        try {
            // The transpiler type checks first; the runtime makes the same modules from the app.
            var transpiler = new fizzle.lua.LuaTranspiler(haxe.io.Path.directory(entry));
            var main = transpiler.addFile(entry);
            var outputs = main != null ? transpiler.transpile() : [];
            transpiler.project.report.sort();
            for (e in transpiler.errors) addFizzleDiagnostic(e, "error");
            if (urlReader == null && Lambda.exists(transpiler.errors, e -> e.message.indexOf("Cannot find file 'fz://") == 0))
                Sys.println("fz:// is served by the fizzle runtime library: give its path with --fizzle-lib (libraries/fizzle.slib)");
            for (w in transpiler.warnings) addFizzleDiagnostic(w, "warning");
            var app = main != null ? fizzleAppClass(transpiler.classes, main) : null;
            if (app != null && app.error != null)
                diagnostics.push({path: entry, line: app.line, column: 1, message: app.error, severity: "error", source: "fizzle"});
            if (main != null && transpiler.errors.length == 0 && app.lua != null)
                fizzleBundle = makeFizzleBundle(outputs, main.module, app.lua);
        }
        catch (e: Dynamic) {
            // A fault in the checker itself should not stop the build: the runtime compiles the
            // app again when it starts, and reports any errors then.
            Sys.println("Warning: the fizzle type check failed: " + e);
            diagnostics.push({path: entry, line: 1, column: 1, message: "The type check failed: " + e, severity: "warning", source: "fizzle"});
        }
        fizzle.sema.FileIO.reader = oldReader;
        fizzle.sema.FileIO.urlRoots = oldRoots;

        var errorCount = 0;
        for (d in diagnostics) {
            if (d.severity == "error") errorCount++;
            Sys.println(d.path + ":" + d.line + ":" + d.column + ": " + d.severity + ": " + d.message);
        }
        Sys.println("fizzle: " + errorCount + " error(s), " + (diagnostics.length - errorCount) + " warning(s)");
        return errorCount == 0;
        #else
        Sys.println("Skipping the fizzle type check: this Gamepak was built without the fizzle library.");
        return true;
        #end
    }

    #if fizzle
    /** Reads `fz://` URLs from `fizzleLibrary`; null when it is not set or cannot be read. */
    function fizzleLibraryReader(): Null<String->Null<String>> {
        var library = fizzleLibrary;
        if (library == null || library == "") return null;
        if (!FileSystem.exists(library)) {
            Sys.println("Warning: the fizzle library was not found: " + library);
            return null;
        }
        if (FileSystem.isDirectory(library)) {
            return (path: String) -> {
                if (!StringTools.startsWith(path, "fz://")) return null;
                var file = library + "/" + path.substr("fz://".length);
                return (FileSystem.exists(file) && !FileSystem.isDirectory(file)) ? File.getContent(file) : null;
            };
        }
        #if (sys && !lua)
        var input = File.read(library, true);
        var entries = try haxe.zip.Reader.readZip(input) catch (e: Dynamic) {
            input.close();
            Sys.println("Warning: could not read the fizzle library " + library + ": " + e);
            return null;
        };
        input.close();
        var byName = new StringMap<haxe.zip.Entry>();
        for (entry in entries) byName.set(entry.fileName, entry);
        return (path: String) -> {
            if (!StringTools.startsWith(path, "fz://")) return null;
            var entry = byName.get(path.substr("fz://".length));
            return entry == null ? null : haxe.zip.Reader.unzip(entry).toString();
        };
        #else
        Sys.println("Warning: this Gamepak cannot read inside " + library + "; give a folder of its files instead");
        return null;
        #end
    }

    /**
     * The class in the app's main file that extends Sunaba.App, as the Lua expression for it
     * (such as `Main`), or why there is none: a main file must declare exactly one, which the
     * fizzle runtime creates once the file has run. The same as FizzleHost.appClass in the
     * fizzle runtime library (Sunaba's fizzle/src/FizzleHost.hx): keep them in step.
     */
    static function fizzleAppClass(classes: Array<fizzle.sema.Symbols.ClassInfo>, entry: fizzle.sema.Symbols.FileInfo): {?lua: String, ?error: String, line: Int} {
        var found = [for (c in classes) if (!c.isForeign && c.ctx.file == entry && fizzleExtendsApp(c)) c];
        if (found.length == 0)
            return {line: 1, error: "The main file must declare a class that extends Sunaba.App, such as `class Main extends App { func init() { ... } }`"};
        if (found.length > 1)
            return {line: found[1].decl.pos.line, error: "The main file declares more than one class that extends Sunaba.App ("
                + [for (c in found) c.name + ", line " + c.decl.pos.line].join("; ") + "); it must declare one"};
        return {line: found[0].decl.pos.line, lua: fizzle.lua.LuaNames.cls(found[0])};
    }

    /** Does `c` extend Sunaba.App, declared (fz://sunaba.fz) or `var App := require("sunaba.App")`? */
    static function fizzleExtendsApp(c: fizzle.sema.Symbols.ClassInfo): Bool {
        if (c.foreignSuper != null) return isAppRequire(c.foreignSuper.decl);
        var s = c.superClass;
        var guard = 0;
        while (s != null && guard++ < 100) {
            if (s.isForeign && s.requirePath == "sunaba.App") return true;
            if (s.foreignSuper != null) return isAppRequire(s.foreignSuper.decl);
            s = s.superClass;
        }
        return false;
    }

    static function isAppRequire(v: fizzle.Ast.VarDecl): Bool {
        return v.init != null && switch v.init.expr {
            case ECall({expr: EIdent("require")}, [{expr: EConst(CString("sunaba.App"))}]): true;
            case _: false;
        }
    }

    /**
     * `return { entry = "Main", app = "Main", modules = { { name = "Main", chunk = "Main.fz", source = "/path/to/src/Main.fz", map = "{...}", lua = [[...]] }, ... } }`:
     * what FizzleHost (the fizzle runtime) hands its loader after compiling an app itself.
     * `app` is the class it creates (fizzleAppClass).
     */
    static function makeFizzleBundle(outputs: Array<fizzle.lua.LuaTranspiler.LuaOutput>, entry: String, app: String): String {
        var b = new StringBuf();
        b.add("-- The app compiled by Gamepak with fizzle; the fizzle runtime loads it instead of compiling the app.\n");
        b.add("return { entry = " + luaQuote(entry) + ", app = " + luaQuote(app) + ", modules = {\n");
        for (o in outputs) {
            var source = o.source.split("\\").join("/");
            var chunk = source.substr(source.lastIndexOf("/") + 1);
            // `source` and `map` (a version 3 source map of `lua`, line for line) let a debugger
            // put breakpoints in the .fz file and show it in stack traces.
            b.add("{ name = " + luaQuote(o.module) + ", chunk = " + luaQuote(chunk) + ", source = " + luaQuote(source)
                + ", map = " + luaQuote(o.map) + ", lua = " + fizzle.lua.LuaTranspiler.longString(o.lua) + " },\n");
        }
        b.add("} }\n");
        return b.toString();
    }

    static function luaQuote(s: String): String {
        return '"' + s.split("\\").join("\\\\").split('"').join('\\"').split("\n").join("\\n") + '"';
    }

    function addFizzleDiagnostic(e: fizzle.Token.ParseError, severity: String) {
        diagnostics.push({
            path: e.pos.file,
            line: e.pos.line,
            column: e.pos.col,
            message: e.message,
            severity: severity,
            source: "fizzle"
        });
    }
    #end

    public function build(snbprojPath: String): Void {
        Sys.println("Building project at: " + snbprojPath);

        snbprojPath = FileSystem.absolutePath(snbprojPath);
        // Paths are split on "/" below; on Windows they come with "\\".
        if (StringTools.contains(snbprojPath, "\\")) {
            snbprojPath = StringTools.replace(snbprojPath, "\\", "/");
        }

        // Here you would implement the logic to build the project
        // For now, we just print a message
        this.snbprojPath = snbprojPath;
        var snbProjPathArray = snbprojPath.split("/");
        this.projDirPath = snbProjPathArray.slice(0, snbProjPathArray.length - 1).join("/");
        Sys.println("Project directory path: " + this.projDirPath);
        var binPath = this.projDirPath + "/bin";
        if (!FileSystem.exists(binPath)) {
            FileSystem.createDirectory(binPath);
            Sys.println("Created bin directory: " + binPath);
        } else {
            Sys.println("Bin directory already exists: " + binPath);
        }

        // Load the XML project file
        try {
            var json = sys.io.File.getContent(snbprojPath);
            this.sprojJson = haxe.Json.parse(json);
            if (this.sprojJson.language == null || this.sprojJson.language == "")
                this.sprojJson.language = "haxe";
            Sys.println("Successfully loaded project JSON.");

            Sys.println("Project name: " + this.sprojJson.name);
            Sys.println("Project version: " + this.sprojJson.version);
            Sys.println("Project type: " + this.sprojJson.type);
            Sys.println("Script directory: " + this.sprojJson.scriptdir);
            Sys.println("Assets directory: " + this.sprojJson.assetsdir);
            Sys.println("API symbols enabled: " + this.sprojJson.apisymbols);
            Sys.println("Source map enabled: " + this.sprojJson.sourcemap);
            Sys.println("Entrypoint: " + this.sprojJson.entrypoint);
            Sys.println("Lua binary: " + this.sprojJson.luabin);
            Sys.println("Libraries: " + (this.sprojJson.libraries != null ? this.sprojJson.libraries.join(", ") : ""));
            Sys.println("Compiler flags: " + (this.sprojJson.compilerFlags != null ? this.sprojJson.compilerFlags.join(", ") : ""));

            if (isAppType(sprojJson.type)) {
                if (zipOutputPath == "") {
                    zipOutputPath = this.projDirPath + "/bin/" + this.sprojJson.name + ".snb";
                }
                else if (StringTools.endsWith(zipOutputPath, ".slib")) {
                    Sys.println("Warning: Output path ends with .slib, changing to .snb");
                    zipOutputPath = StringTools.replace(zipOutputPath, ".slib", ".snb");
                }
                else if (StringTools.endsWith(zipOutputPath, ".snb")) {
                    // Do nothing, already correct
                }
                else {
                    zipOutputPath += ".snb";
                }
            }
            else if (sprojJson.type == "library" || sprojJson.type == "plugin") {
                if (zipOutputPath == "") {
                    zipOutputPath = this.projDirPath + "/bin/" + this.sprojJson.name + ".slib";
                }
                else if (StringTools.endsWith(zipOutputPath, ".snb")) {
                    Sys.println("Warning: Output path ends with .snb, changing to .slib");
                    zipOutputPath = StringTools.replace(zipOutputPath, ".snb", ".slib");
                }
                else if (StringTools.endsWith(zipOutputPath, ".slib")) {
                    // Do nothing, already correct
                }
                else {
                    zipOutputPath += ".slib";
                }
            } else {
                Sys.println("Unknown project type: " + this.sprojJson.type);
                Sys.exit(1);
                return;
            }

            var mainLuaPath: String = "";
            var mainLuaContent: Bytes = null;

            diagnostics = [];
            if (this.sprojJson.language == "fizzle" && !this.checkFizzle()) {
                Sys.println("fizzle type check failed");
                Sys.exit(1);
                return;
            }

            if (this.sprojJson.language == "haxe") {
                var command = this.generateHaxeBuildCommand();
                Sys.println("Generated Haxe build command: " + command);

                Sys.println("Output path for binary: " + zipOutputPath);

                var hxres = Sys.command("cd \"" + this.projDirPath + "\" && " + command);

                if (hxres != 0) {
                    Sys.println("Haxe build command failed with exit code: " + hxres);
                    Sys.exit(hxres);
                    return;
                }

                Sys.println("Haxe build command executed successfully.");

                mainLuaPath = this.projDirPath + "/" + this.sprojJson.luabin;
                if (!FileSystem.exists(mainLuaPath)) {
                    Sys.println("Main Lua file does not exist: " + mainLuaPath);
                    Sys.exit(1);
                    return;
                }

                //Sys.println("Reading main Lua file: " + mainLuaPath);
                mainLuaContent = File.getBytes(mainLuaPath);
            }

            // Create the zip file using haxe.zip.Writer
            //Sys.println("Creating zip file at: " + zipOutputPath);
            var out = sys.io.File.write(zipOutputPath, true);
            var writer = new haxe.zip.Writer(out);

            var rootFolders: Array<VFolder> = [];
            var rootFiles: Array<VFile> = [];
            var folderMap = new StringMap<VFolder>();

            // Collect all zip entries in a list
            var entries = new haxe.ds.List<haxe.zip.Entry>();

            if (this.sprojJson.language == "haxe") {
                //Sys.println("Adding main Lua file to zip: " + this.snbProjJson.luabin);
                // Add main Lua file to the zip
                var entry:haxe.zip.Entry = {
                    fileName: this.sprojJson.luabin,
                    fileTime: Date.now(),
                    dataSize: mainLuaContent.length,
                    fileSize: mainLuaContent.length,
                    data: mainLuaContent,
                    crc32: haxe.crypto.Crc32.make(mainLuaContent),
                    compressed: false
                };
                entries.add(entry);
                rootFiles.push({
                    name: this.sprojJson.luabin,
                    path: this.sprojJson.luabin
                });
                FileSystem.deleteFile(mainLuaPath);

                if (this.sprojJson.sourcemap != false) {
                    var sourceMapName = this.sprojJson.luabin + ".map";
                    var sourceMapPath = this.projDirPath + "/" + sourceMapName;
                    if (FileSystem.exists(sourceMapPath)) {
                        //Sys.println("Adding source map file: " + sourceMapName);
                        var sourceMapContent = File.getBytes(sourceMapPath);
                        var sourceMapEntry:haxe.zip.Entry = {
                            fileName: sourceMapName,
                            fileSize: sourceMapContent.length,
                            dataSize: sourceMapContent.length,
                            fileTime: Date.now(),
                            data: sourceMapContent,
                            crc32: haxe.crypto.Crc32.make(sourceMapContent),
                            compressed: false
                        };
                        entries.add(sourceMapEntry);
                        rootFiles.push({
                            name: sourceMapName,
                            path: sourceMapName
                        });
                        FileSystem.deleteFile(sourceMapPath);
                    } else {
                        Sys.println("Source map file does not exist, skipping: " + sourceMapName);
                    }
                }
                if (this.sprojJson.apisymbols != false) {
                    var typesXmlPath = this.projDirPath + "/types.xml";
                    if (FileSystem.exists(typesXmlPath)) {
                        //Sys.println("Adding types XML file: types.xml");
                        var typesXmlContent = File.getBytes(typesXmlPath);
                        var typesXmlEntry:haxe.zip.Entry = {
                            fileName: "types.xml",
                            fileSize: typesXmlContent.length,
                            dataSize: typesXmlContent.length,
                            fileTime: Date.now(),
                            data: typesXmlContent,
                            crc32: haxe.crypto.Crc32.make(typesXmlContent),
                            compressed: false
                        };
                        entries.add(typesXmlEntry);
                        rootFiles.push({
                            name: "types.xml",
                            path: "types.xml"
                        });
                        FileSystem.deleteFile(typesXmlPath);
                    } else {
                        Sys.println("Types XML file does not exist, skipping.");
                    }
                }
            }


            {
                var assets = packageFiles(true);

                var assetKeys = [];
                for (k in assets.keys()) assetKeys.push(k);
                //Sys.println("Found " + assetKeys.length + " asset files in the project.");

                // Add all asset files to the zip
                for (assetKey in assetKeys) {
                    var newAssetPath = assetKey;
                    var newAssetPathArr = newAssetPath.split("/");
                    if (newAssetPathArr.length > 1) {
                        var folderPath = newAssetPathArr.slice(0, newAssetPathArr.length - 1).join("/");
                        var vfolder: VFolder;
                        if (!folderMap.exists(folderPath)) {
                            vfolder = this.ensureVFolder(folderMap, rootFolders, folderPath);
                        } else {
                            vfolder = folderMap.get(folderPath);
                        }
                        vfolder.files.push({
                            name: newAssetPathArr[newAssetPathArr.length - 1],
                            path: newAssetPath
                        });
                    }
                    else {
                        rootFiles.push({
                            name: newAssetPath,
                            path: newAssetPath
                        });
                    }
                    var assetContent = File.getBytes(assets.get(assetKey));
                    for (resourceFormat in resourceFormats) {
                        if (StringTools.endsWith(assetKey, resourceFormat)) {
                            newAssetPath += ".dat";
                            var assetStr = assetContent.toString();
                            var assetData = Json.parse(assetStr);
#if lua
#else
                            assetContent = MsgPack.encode(assetData);
#end
                            break;
                        }
                    }
                    Sys.println("Adding asset file: " + assetKey);
                    var assetEntry:haxe.zip.Entry = {
                        fileName: newAssetPath,
                        fileSize: assetContent.length,
                        dataSize: assetContent.length,
                        fileTime: Date.now(),
                        data: assetContent,
                        crc32: haxe.crypto.Crc32.make(assetContent),
                        compressed: false
                    };
                    entries.add(assetEntry);
                }
            }
            

            Sys.println("creating header for zip file");

            var runtime = this.sprojJson.language;
            if (runtime == "lua") {
                runtime = "sunaba-lua";
            }

            var header : HeaderFile = {
                name: this.sprojJson.name,
                version: this.sprojJson.version,
                rootUrl: this.sprojJson.rootUrl,
                luabin: this.sprojJson.luabin,
                runtime: runtime,
                type: this.sprojJson.type
            };
            if ((this.sprojJson.language == "lua" || this.sprojJson.language == "fizzle") && this.sprojJson.pluginEntrypoint != null && this.sprojJson.pluginEntrypoint != "")
                header.pluginEntrypoint = this.sprojJson.pluginEntrypoint;
            rootFiles.push({
                name: "header.json",
                path: "header.json"
            });

            if (fizzleBundle != null) {
                var bundleName = fizzleBundleName();
                var bundleContent = haxe.io.Bytes.ofString(fizzleBundle);
                entries.add({
                    fileName: bundleName,
                    fileSize: bundleContent.length,
                    dataSize: bundleContent.length,
                    fileTime: Date.now(),
                    data: bundleContent,
                    crc32: haxe.crypto.Crc32.make(bundleContent),
                    compressed: false
                });
                rootFiles.push({name: bundleName, path: bundleName});
                Sys.println("Added File: " + bundleName);
            }

            var headerJson = haxe.Json.stringify(header);
            Sys.println("Adding header to zip file: header.json");
            var headerContent = haxe.io.Bytes.ofString(headerJson);
            var headerEntry:haxe.zip.Entry = {
                fileName: "header.json",
                fileSize: headerContent.length,
                dataSize: headerContent.length,
                fileTime: Date.now(),
                data: headerContent,
                crc32: haxe.crypto.Crc32.make(headerContent),
                compressed: false
            };
            entries.add(headerEntry);

            var vFileSystem: VFileSystem = {
                folders: rootFolders,
                files: rootFiles
            };

            var vfsjson = haxe.Json.stringify(vFileSystem);
            var vfsEntry:haxe.zip.Entry = {
                fileName: "filesystem.json",
                fileSize: vfsjson.length,
                dataSize: vfsjson.length,
                fileTime: Date.now(),
                data: haxe.io.Bytes.ofString(vfsjson),
                crc32: haxe.crypto.Crc32.make(haxe.io.Bytes.ofString(vfsjson)),
                compressed: false
            };
            entries.add(vfsEntry);

            writer.write(entries);
            // Close the output stream
            out.close();

            if (this.markExecutable) {
                // Mark the output file as executable
                Sys.println("Marking output file as executable: " + zipOutputPath);
                /*var shebang = "#!/usr/bin/env sunaba\n"; // or "#!/usr/bin/env sh\n"
                var zipBytes = File.getBytes(zipOutputPath);
                var shebangBytes = Bytes.ofString(shebang);
        
                // Combine shebang + zip
                var outputBytes = Bytes.alloc(shebangBytes.length + zipBytes.length);
                outputBytes.blit(0, shebangBytes, 0, shebangBytes.length);
                outputBytes.blit(shebangBytes.length, zipBytes, 0, zipBytes.length);

                // Write to new executable file
                var out = File.write(zipOutputPath, true); // binary mode
                out.write(outputBytes);
                out.close();

                if (sprojJson.type == "executable") {
                    Sys.println("snb file created successfully at: " + zipOutputPath);
                }
                else if (sprojJson.type == "library") {
                    Sys.println("slib file created successfully at: " + zipOutputPath);
                }*/
            }

            
            
        } catch (e: Dynamic) {
            Sys.println("Error loading project JSON: " + e);
            Sys.exit(1);
            return;
        }
    }

    private function ensureVFolder(folderMap:StringMap<VFolder>, rootFolders:Array<VFolder>, folderPath:String): VFolder {
        var segments = folderPath.split("/");
        var parent:VFolder = null;
        var currentPath = "";
        for (segment in segments) {
            currentPath = if (currentPath == "") segment else currentPath + "/" + segment;
            var folder:VFolder;
            if (folderMap.exists(currentPath)) {
                folder = folderMap.get(currentPath);
            } else {
                folder = {
                    name: segment,
                    path: currentPath,
                    folders: [],
                    files: []
                };
                folderMap.set(currentPath, folder);
                if (parent == null) {
                    rootFolders.push(folder);
                } else if (!parent.folders.contains(folder)) {
                    parent.folders.push(folder);
                }
            }
            parent = folder;
        }
        return parent;
    }

    public var jsonToMsgpackConverter: (String) -> Bytes;

    public var cnt: Int = 0;

    public function yield() {
        cnt++;
    #if lua
        Coroutine.yield();
    #end
    }

    /** Bytes read from a file before buildCoroutine pauses for a frame. */
    static inline var READ_CHUNK: Int = 64 * 1024;

    /**
     * Pauses the build coroutine without counting a step: unlike yield(), it doesn't
     * advance cnt, so the progress that buildCoroutineCount predicts stays right.
     */
    function pause() {
    #if lua
        Coroutine.yield();
    #end
    }

    /**
     * File.getBytes for buildCoroutine. On Lua, File.getBytes reads a byte per call
     * and can't pause, so a large file (main.lua is several MB) holds the frame for
     * seconds or minutes. This reads in chunks and pauses after each one.
     */
    function readFileCR(path: String): Bytes {
    #if lua
        var size = FileSystem.stat(path).size;
        var bytes = Bytes.alloc(size);
        var handle = lua.Io.open(path, "rb");
        if (handle == null) throw "Could not open " + path;
        var pos = 0;
        while (pos < size) {
            var chunk: String = handle.read(READ_CHUNK);
            if (chunk == null) break;
            var length = lua.NativeStringTools.len(chunk);
            for (i in 0...length) {
                bytes.set(pos + i, lua.NativeStringTools.byte(chunk, i + 1));
            }
            pos += length;
            pause();
        }
        handle.close();
        return pos == size ? bytes : bytes.sub(0, pos);
    #else
        return File.getBytes(path);
    #end
    }

    /**
     * Optional: adds the file at diskPath to the zip as zipPath, without its bytes going
     * through Haxe. On Lua, bytes are handled one at a time, which takes minutes for a
     * several-MB main.lua, so a host that can copy files natively should set this.
     * Unset, buildCoroutine reads the file and calls addToZipFile.
     */
    public var addFileFromDisk: (zipPath: String, diskPath: String)->Void = null;

    /** Adds a file on disk to the zip from buildCoroutine. */
    function addFileCR(zipPath: String, diskPath: String) {
        if (addFileFromDisk != null) addFileFromDisk(zipPath, diskPath);
        else addToZipFile(zipPath, readFileCR(diskPath));
    }

    public var addToZipFile: (String, Bytes)->Void = null;
    public var createZip: (String)->Void = null;
    public var buildZip: (String)->Void = null;

    public var skipAssets: Bool = false;

#if lua
    public function buildCoroutine(snbprojPath: String): lua.Coroutine<()->Void> {
        if (createZip == null) {
            throw "1";
        }
        if (addToZipFile == null) {
            throw "2";
        }
        if (buildZip == null) {
            throw "3";
        }
    return Coroutine.create(() -> {
#else
    public function buildCoroutine(snbprojPath: String): Void {
        if (createZip == null) {
            throw "1";
        }
        if (addToZipFile == null) {
            throw "2";
        }
        if (buildZip == null) {
            throw "3";
        }
#end

        // ---------------------------------
        // Phase 1: Initial setup and paths
        // ---------------------------------
        cnt = 0;
        Sys.println("Building project at: " + snbprojPath);

        if (StringTools.contains(snbprojPath, "\\")) {
            snbprojPath = StringTools.replace(snbprojPath, "\\", "/");
        }
        this.snbprojPath = snbprojPath;
        var snbProjPathArray = snbprojPath.split("/");
        this.projDirPath = snbProjPathArray.slice(0, snbProjPathArray.length - 1).join("/");
        Sys.println("Project directory path: " + this.projDirPath);

        var binPath = this.projDirPath + "/bin";
        if (!FileSystem.exists(binPath)) {
            FileSystem.createDirectory(binPath);
            Sys.println("Created bin directory: " + binPath);
        } else {
            Sys.println("Bin directory already exists: " + binPath);
        }
        yield(); // ✅ safe yield

        // ---------------------------
        // Phase 2: Load project JSON
        // ---------------------------
        try {
            var json = sys.io.File.getContent(snbprojPath);
            this.sprojJson = haxe.Json.parse(json);
            if (this.sprojJson.language == null || this.sprojJson.language == "")
                this.sprojJson.language = "haxe";
            Sys.println("Successfully loaded project JSON.");
            Sys.println("Project name: " + this.sprojJson.name);
            Sys.println("Project version: " + this.sprojJson.version);
            Sys.println("Project type: " + this.sprojJson.type);
        } catch (e: Dynamic) {
            Sys.println("Error loading project JSON: " + e);
            throw "Error loading project JSON: " + e;
            return;
        }
        yield();

        // -------------------------------
        // Phase 3: Determine output path
        // -------------------------------
        if (isAppType(sprojJson.type)) {
            if (zipOutputPath == "") {
                zipOutputPath = this.projDirPath + "/bin/" + this.sprojJson.name + ".snb";
            } else if (StringTools.endsWith(zipOutputPath, ".slib")) {
                Sys.println("Warning: Output path ends with .slib, changing to .snb");
                zipOutputPath = StringTools.replace(zipOutputPath, ".slib", ".snb");
            } else if (!StringTools.endsWith(zipOutputPath, ".snb")) {
                zipOutputPath += ".snb";
            }
        } else if (sprojJson.type == "library" || sprojJson.type == "plugin") {
            if (zipOutputPath == "") {
                zipOutputPath = this.projDirPath + "/bin/" + this.sprojJson.name + ".slib";
            } else if (StringTools.endsWith(zipOutputPath, ".snb")) {
                Sys.println("Warning: Output path ends with .snb, changing to .slib");
                zipOutputPath = StringTools.replace(zipOutputPath, ".snb", ".slib");
            } else if (!StringTools.endsWith(zipOutputPath, ".slib")) {
                zipOutputPath += ".slib";
            }
        } else {
            Sys.println("Unknown project type: " + this.sprojJson.type);
            throw "Unknown project type: " + this.sprojJson.type;
            return;
        }
        yield();

        createZip(zipOutputPath);

        // ----------------------------------
        // Phase 3b: fizzle type check
        // ----------------------------------
        diagnostics = [];
        if (this.sprojJson.language == "fizzle") {
            if (!this.checkFizzle()) {
                throw "fizzle type check failed";
                return;
            }
            yield();
        }

        // -----------------------------
        // Phase 4: Haxe build command
        // -----------------------------
        if (this.sprojJson.language == "haxe") {
            var command = this.generateHaxeBuildCommand();
            Sys.println("Generated Haxe build command: " + command);

            var hxres = -1;
            if (Sys.systemName() == "Windows") {
                Sys.setCwd(this.projDirPath);
                hxres = Sys.command("cd " + this.projDirPath + " && " + command);
            }
            else {
                var shellscript = "#!/bin/sh\n";
                shellscript += "cd \"" + this.projDirPath + "\"\n";
                shellscript += command;

                var shpath = this.projDirPath + "/.studio/build-game-code.sh";
                if (StringTools.endsWith(this.projDirPath, "/")) {
                    shpath = this.projDirPath + ".studio/build-game-code.sh";
                }

                File.saveContent(shpath, shellscript);

                chmodder(shpath);

                hxres = Sys.command(shpath);
            }

            if (hxres != 0) {
                Sys.println("Haxe build command failed with exit code: " + hxres);
                throw "Haxe build command failed with exit code: " + hxres;
                return;
            }
            Sys.println("Haxe build command executed successfully.");
            yield();
        }


        var rootFolders: Array<VFolder> = [];
        var rootFiles: Array<VFile> = [];
        var folderMap = new StringMap<VFolder>();

        // ---------------------------------
        // Phase 5: Add main Lua file to zip
        // ---------------------------------
        var mainLuaPath = this.projDirPath + "/" + this.sprojJson.luabin;
        if (this.sprojJson.language == "haxe") {
            trace(mainLuaPath, FileSystem.exists(mainLuaPath));
            if (!FileSystem.exists(mainLuaPath)) {
                Sys.println("Main Lua file does not exist: " + mainLuaPath);
                throw "Main Lua file does not exist: " + mainLuaPath;
                return;
            }

            addFileCR(this.sprojJson.luabin, mainLuaPath);
            rootFiles.push({
                name: this.sprojJson.luabin,
                path: this.sprojJson.luabin
            });
            FileSystem.deleteFile(mainLuaPath);
            Sys.println("Added File: main.lua");
            yield();

            // --------------------------------
            // Phase 6: Add optional source map
            // --------------------------------
            if (this.sprojJson.sourcemap != false) {
                var sourceMapName = this.sprojJson.luabin + ".map";
                var sourceMapPath = this.projDirPath + "/" + sourceMapName;
                if (FileSystem.exists(sourceMapPath)) {
                    addFileCR(sourceMapName, sourceMapPath);
                    FileSystem.deleteFile(sourceMapPath);
                }
                rootFiles.push({
                    name: sourceMapName,
                    path: sourceMapName
                });
                Sys.println("Added File: " + sourceMapName);
            }
            yield();

            // --------------------------------
            // Phase 7: Add API symbols if any
            // --------------------------------
            if (this.sprojJson.apisymbols != false) {
                var typesXmlPath = this.projDirPath + "/types.xml";
                if (FileSystem.exists(typesXmlPath)) {
                    addFileCR("types.xml", typesXmlPath);
                    FileSystem.deleteFile(typesXmlPath);
                }
                rootFiles.push({
                    name: "types.xml",
                    path: "types.xml"
                });
                Sys.println("Added File: types.xml");
            }
            yield();
        }

        // ----------------------------
        // Phase 8: Add assets to zip
        // ----------------------------
        {
            var assets = packageFiles(!skipAssets);
            yield();
            for (assetKey in assets.keys()) {
                trace(assetKey);
                var assetFile = assets.get(assetKey);
                // Set only for resources converted to MessagePack; other assets are copied.
                var assetContent: Bytes = null;
                yield();
                var newAssetPath = assetKey;
                var newAssetPathArr = newAssetPath.split("/");
                if (newAssetPathArr.length > 1) {
                    var folderPath = newAssetPathArr.slice(0, newAssetPathArr.length - 1).join("/");
                    var vfolder: VFolder;
                    if (!folderMap.exists(folderPath)) {
                        vfolder = this.ensureVFolder(folderMap, rootFolders, folderPath);
                    } else {
                        vfolder = folderMap.get(folderPath);
                    }
                    vfolder.files.push({
                        name: newAssetPathArr[newAssetPathArr.length - 1],
                        path: newAssetPath
                    });
                }
                else {
                    rootFiles.push({
                        name: newAssetPath,
                        path: newAssetPath
                    });
                }
                yield();
                for (resourceFormat in resourceFormats) {
                    if (StringTools.endsWith(assetKey, resourceFormat)) {
                        newAssetPath += ".dat";
                        yield();
                        // One read of the whole file; Bytes.toString would go a byte at a time.
                        var assetStr = File.getContent(assetFile);
                        yield();
                        assetContent = jsonToMsgpackConverter(assetStr);
                    }
                    yield();
                }
                yield();
                if (assetContent != null) addToZipFile(newAssetPath, assetContent);
                else addFileCR(newAssetPath, assetFile);
                Sys.println("Added File: " + newAssetPath);
                yield();
            }
        }
        yield();


        var runtime = this.sprojJson.language;
        if (runtime == "lua") {
            runtime = "sunaba-lua";
        }

        // ------------------------------
        // Phase 9: Add header.json entry
        // ------------------------------
        var header : HeaderFile = {
            name: this.sprojJson.name,
            version: this.sprojJson.version,
            rootUrl: this.sprojJson.rootUrl,
            luabin: this.sprojJson.luabin,
            runtime: runtime,
            type: this.sprojJson.type
        };
        if ((this.sprojJson.language == "lua" || this.sprojJson.language == "fizzle") && this.sprojJson.pluginEntrypoint != null && this.sprojJson.pluginEntrypoint != "")
            header.pluginEntrypoint = this.sprojJson.pluginEntrypoint;
        // fizzle: the compiled app, added even when assets are skipped, so it is never stale.
        if (fizzleBundle != null) {
            addToZipFile(fizzleBundleName(), haxe.io.Bytes.ofString(fizzleBundle));
            rootFiles.push({name: fizzleBundleName(), path: fizzleBundleName()});
            Sys.println("Added File: " + fizzleBundleName());
            yield();
        }

        var headerJson = haxe.Json.stringify(header);
        var headerContent = haxe.io.Bytes.ofString(headerJson);
        addToZipFile("header.json", headerContent);
        rootFiles.push({
            name: "header.json",
            path: "header.json"
        });
        Sys.println("Added File: header.json");
        yield();

        var vFileSystem: VFileSystem = {
            folders: rootFolders,
            files: rootFiles
        };

        var vfsjson = haxe.Json.stringify(vFileSystem);
        addToZipFile("filesystem.json", haxe.io.Bytes.ofString(vfsjson));

        // ---------------------------------
        // Phase 10: Write zip file to disk
        // ---------------------------------
        buildZip(zipOutputPath);
        Sys.println("Zip file created successfully at: " + zipOutputPath);
        yield();

        // ---------------------------------
        // Phase 11: Mark as executable
        // ---------------------------------
        if (this.markExecutable) {
            /*var shebang = "#!/usr/bin/env sunaba\n";
            var zipBytes = readFileCR(zipOutputPath);
            var shebangBytes = Bytes.ofString(shebang);
            var outputBytes = Bytes.alloc(shebangBytes.length + zipBytes.length);
            outputBytes.blit(0, shebangBytes, 0, shebangBytes.length);
            outputBytes.blit(shebangBytes.length, zipBytes, 0, zipBytes.length);

            var outExec = File.write(zipOutputPath, true);
            outExec.write(outputBytes);
            outExec.close();
            Sys.println("Marked as executable: " + zipOutputPath);*/
        }
        yield();

        Sys.println("Build complete: " + zipOutputPath);
#if lua
    });
#else
#end
}

    /** The files under dir, by their path in the project, mapped to their path on disk. */
    function packageFiles(includeAssets:Bool):StringMap<String> {
        var files = new StringMap<String>();
        function collect(folder:String, relative:String, scriptsOnly:Bool) {
            for (name in FileSystem.readDirectory(folder)) {
                var disk = folder + "/" + name;
                var key = relative + name;
                if (FileSystem.isDirectory(disk)) collect(disk, key + "/", scriptsOnly);
                else if (!scriptsOnly || StringTools.endsWith(name.toLowerCase(), ".fz")) files.set(key, disk);
            }
        }
        var assets = projDirPath + "/" + sprojJson.assetsdir;
        if (includeAssets && FileSystem.exists(assets)) collect(assets, "", false);
        if (sprojJson.language == "fizzle" && sprojJson.scriptdir != null && sprojJson.scriptdir != "")
            collect(projDirPath + "/" + sprojJson.scriptdir, "", true);
        return files;
    }
    private function getAllFilePathsCR(dir:String): StringMap<String> {
        if (!FileSystem.exists(dir)) {
            throw "Directory does not exist: " + dir;
        }

        var vdir = StringTools.replace(dir, this.projDirPath, "");

        var assets = new StringMap<String>();

        for (f in FileSystem.readDirectory(dir)) {
            var filePath = dir + "/" + f;
            if (FileSystem.isDirectory(filePath)) {
                // Recursively get files from subdirectory
                var subAssets = getAllFilePathsCR(filePath);
                for (key in subAssets.keys()) {
                    assets.set(key, subAssets.get(key));
                    yield();
                }
                yield();
            } else {
                var vfilePath = StringTools.replace(filePath, this.projDirPath, "");
                if (StringTools.startsWith(vfilePath, "/")) {
                    vfilePath = vfilePath.substr(1);
                }
                //Sys.println("Adding file to assets: " + vfilePath);
                assets.set(vfilePath, filePath);
                yield();
            }
        }

        return assets;
    }

    public function buildCoroutineCount(snbprojPath: String): Int {
        // ---------------------------------
        // Phase 1: Initial setup and paths
        // ---------------------------------
        var count = 1;

        count++;

        // -------------------------------
        // Phase 3: Determine output path
        // -------------------------------
        count++;

        // Phase 3b: fizzle type check
        if (this.sprojJson.language == "fizzle") {
            count++;
        }

        if (this.sprojJson.language == "haxe") {
            // -----------------------------
            // Phase 4: Haxe build command
            // -----------------------------
            count++;

            // ---------------------------------
            // Phase 5: Add main Lua file to zip
            // ---------------------------------
            count++;

            // --------------------------------
            // Phase 6: Add optional source map
            // --------------------------------
            count++;

            // --------------------------------
            // Phase 7: Add API symbols if any
            // --------------------------------
            count++;
        }



        // ----------------------------
        // Phase 8: Add assets to zip
        // ----------------------------
        {
            var assets = packageFiles(!skipAssets);
            count++;
            for (assetKey in assets.keys()) {
                trace(assetKey);
                count++;
                var newAssetPath = assetKey;
                count++;
                for (resourceFormat in resourceFormats) {
                    if (StringTools.endsWith(assetKey, resourceFormat)) {
                        count++;
                        count++;
                    }
                    count++;
                }
                count++;
                count++;
            }
        }
        count++;

        // ------------------------------
        // Phase 9: Add header.json entry
        // ------------------------------
        count++;

        // ---------------------------------
        // Phase 10: Write zip file to disk
        // ---------------------------------
        count++;

        // ---------------------------------
        // Phase 11: Mark as executable
        // ---------------------------------
        if (this.markExecutable) {
            /*var shebang = "#!/usr/bin/env sunaba\n";
            var zipBytes = File.getBytes(zipOutputPath);
            var shebangBytes = Bytes.ofString(shebang);
            var outputBytes = Bytes.alloc(shebangBytes.length + zipBytes.length);
            outputBytes.blit(0, shebangBytes, 0, shebangBytes.length);
            outputBytes.blit(shebangBytes.length, zipBytes, 0, zipBytes.length);

            var outExec = File.write(zipOutputPath, true);
            outExec.write(outputBytes);
            outExec.close();
            Sys.println("Marked as executable: " + zipOutputPath);*/
        }
        count++;

        return count;
}

    private function getAllFilesCount(dir:String): Int{
        var count = 0;
        if (!FileSystem.exists(dir)) {
            throw "Directory does not exist: " + dir;
        }

        var vdir = StringTools.replace(dir, this.projDirPath, "");

        var assets = new StringMap<Bytes>();

        for (f in FileSystem.readDirectory(dir)) {
            var filePath = dir + "/" + f;
            if (FileSystem.isDirectory(filePath)) {
                // Recursively get files from subdirectory
                var subAssets = getAllFilesCount(filePath);
                count += subAssets;
            } else {
                count++;
            }
        }

        return count;
    }

    private function generateHaxeBuildCommand(): String {

        var hxml = generateHaxeBuildHxml();
        var hxmlPath = "" + projDirPath + "/build.hxml";

        File.saveContent(hxmlPath, hxml);

        var haxePath: String = this.haxePath;

        if (StringTools.contains(haxePath, " ")) {
            haxePath = "\"" + this.haxePath + "\"";
        }

        var command = "" + haxePath + " \"" + hxmlPath + "\"";

        return command;
        /*var command = this.haxePath + " --class-path " + this.projDirPath + "/" + this.snbProjJson.scriptdir + " -main " + this.snbProjJson.entrypoint + " --library sunaba";
        if (this.snbProjJson.apisymbols != false) {
            command += " --xml " + this.projDirPath + "/types.xml";
        }
        if (this.snbProjJson.sourcemap != false) {
            command += " -D source-map";
        }
        command += " -lua " + this.projDirPath + "/" + this.snbProjJson.luabin += " -D lua-ver 5.4";

        var librariesStr = "";
        for (lib in this.snbProjJson.libraries) {
            librariesStr += " --library " + lib;
        }
        command += " " + this.snbProjJson.compilerFlags.join(" ");
        return command;*/
    }

    var useExternApi = false;

    // Project types that run as an app and are packed as .snb. A minigame is an app whose
    // entrypoint extends sunaba.Minigame; the type is carried in header.json so the player
    // can tell the two apart.
    public static function isAppType(type: String): Bool {
        return type == "executable" || type == "minigame";
    }

    private function generateHaxeBuildHxml(): String {
        var command = "--class-path \"" + this.sprojJson.scriptdir + "\"\n-main " + this.sprojJson.entrypoint + "\n--library libsunaba";
        if (sprojJson.type == "plugin") {
            command = "--class-path \"" + this.sprojJson.scriptdir + "\"\n-main " + this.sprojJson.pluginEntrypoint + "\n--library libsunaba\n--library sunaba-git\n--library sunaba-studio\n--library gamepak";
        }
        if (this.sprojJson.apisymbols != false) {
            command += "\n--xml types.xml";
        }
        if (this.sprojJson.sourcemap != false) {
            command += "\n-D source-map";
        }
        command += "\n-lua \"" + this.sprojJson.luabin += "\"\n-D lua-vanilla";

        var librariesStr = "";
        if (this.sprojJson.libraries != null) {
            for (lib in this.sprojJson.libraries) {
                librariesStr += "\n--library " + lib;
            }
        }
        command += librariesStr;
        command += "\n" + this.sprojJson.compilerFlags.join("\n");
        return command;
    }

    private function getAllFiles(dir:String): StringMap<Bytes> {
        if (!FileSystem.exists(dir)) {
            throw "Directory does not exist: " + dir;
        }

        var vdir = StringTools.replace(dir, this.projDirPath, "");

        var assets = new StringMap<Bytes>();

        for (f in FileSystem.readDirectory(dir)) {
            var filePath = dir + "/" + f;
            if (FileSystem.isDirectory(filePath)) {
                // Recursively get files from subdirectory
                var subAssets = getAllFiles(filePath);
                for (key in subAssets.keys()) {
                    assets.set(key, subAssets.get(key));
                }
            } else {
                // Read file content
                var content = File.getBytes(filePath);
                var vfilePath = StringTools.replace(filePath, this.projDirPath, "");
                if (StringTools.startsWith(vfilePath, "/")) {
                    vfilePath = vfilePath.substr(1);
                }
                //Sys.println("Adding file to assets: " + vfilePath);
                assets.set(vfilePath, content);
            }
        }

        return assets;
    }
}