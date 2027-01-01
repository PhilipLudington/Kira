const std = @import("std");
const Kira = @import("Kira");
const compat = @import("compat");
const Allocator = std.mem.Allocator;

const version = "0.12.0";

/// Command-line interface modes
const Mode = enum {
    repl,
    run,
    check,
    fmt,
    build,
    test_cmd,
    bench_cmd,
    lsp,
    doc,
    init,
    help,
    version_info,
};

/// Parsed command-line arguments
const Args = struct {
    mode: Mode,
    file_path: ?[]const u8,
    show_tokens: bool,
    show_ast: bool,
    no_color: bool,
    fmt_check: bool,
    output_path: ?[]const u8,
    /// Project name for init command
    init_name: ?[]const u8,
    /// Arguments passed to the Kira program (after the file path)
    user_args: []const []const u8,
    /// Benchmark: emit JSON output instead of human-readable
    bench_json: bool,
    /// Benchmark: number of iterations (0 = auto)
    bench_iterations: u32,
    /// Test: emit coverage report
    coverage: bool,
    /// Test: emit JSON coverage report
    coverage_json: bool,
    /// Build: library mode (no main required, emit .h and .kl)
    lib_mode: bool,
    /// Build: emit header/extern block only (no codegen)
    emit_header: bool,
    /// Build: emit JSON type manifest only (no codegen)
    emit_manifest: bool,
};

fn doNothingOnSignal(_: std.posix.SIG) callconv(.c) void {}

/// Makes a write to a closed pipe return an error instead of killing the
/// process. A handler, not `SIG.IGN`: child processes would inherit that.
fn ignoreSigpipe() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = doNothingOnSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &action, null);
}

pub fn main(minimal: std.process.Init.Minimal) !void {
    ignoreSigpipe();

    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const raw_args = try compat.argsAllocFromMinimal(minimal, allocator);
    defer compat.argsFree(allocator, raw_args);

    const args = parseArgs(raw_args) catch |err| {
        const stderr = compat.File.stderr();
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Error: {}\n", .{err}) catch "Error parsing arguments\n";
        stderr.writeAll(msg) catch {};
        stderr.writeAll("Usage: kira [command] [options] [file]\n") catch {};
        stderr.writeAll("Run 'kira --help' for more information.\n") catch {};
        std.process.exit(1);
    };

    // Determine if color output should be used
    const use_color = !args.no_color and Kira.diagnostic.isTTY(compat.File.stderr());

    switch (args.mode) {
        .help => printHelp(),
        .version_info => printVersion(),
        .run => {
            if (args.file_path) |path| {
                runFile(allocator, path, false, args.user_args, use_color) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'run' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira run <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
        .check => {
            if (args.file_path) |path| {
                checkFile(allocator, path, use_color) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'check' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira check <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
        .fmt => {
            if (args.file_path) |path| {
                fmtFile(allocator, path, args.fmt_check) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'fmt' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira fmt [--check] <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
        .build => {
            if (args.file_path) |path| {
                buildFile(allocator, path, args.output_path, use_color, args.lib_mode, args.emit_header, args.emit_manifest) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'build' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira build [--lib] [--emit-header] [--manifest] [--output <path>] <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
        .doc => {
            docPath(allocator, args.file_path orelse ".", args.output_path) catch |err| {
                reportError(err);
                std.process.exit(1);
            };
        },
        .init => {
            initProject(allocator, args.init_name) catch |err| {
                reportError(err);
                std.process.exit(1);
            };
        },
        .lsp => runLsp(allocator) catch |err| {
            reportError(err);
            std.process.exit(1);
        },
        .repl => runRepl(allocator) catch |err| {
            reportError(err);
            std.process.exit(1);
        },
        .test_cmd => {
            if (args.file_path) |path| {
                testFile(allocator, path, args.user_args, use_color, args.coverage, args.coverage_json) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'test' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira test [--coverage] [--coverage-json] <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
        .bench_cmd => {
            if (args.file_path) |path| {
                benchPath(allocator, path, args.bench_json, args.bench_iterations, use_color) catch |err| {
                    reportError(err);
                    std.process.exit(1);
                };
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Error: 'bench' command requires a file path\n") catch {};
                stderr.writeAll("Usage: kira bench [--json] [--iterations N] <file.ki>\n") catch {};
                std.process.exit(1);
            }
        },
    }
}

fn reportError(err: anyerror) void {
    const stderr = compat.File.stderr();
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Error: {}\n", .{err}) catch "Error occurred\n";
    stderr.writeAll(msg) catch {};
}

/// Load project configuration for a source file, with CWD fallback.
///
/// First tries to load kira.toml from the file's directory. If the loaded
/// config is a subpackage (no version field), reinitializes from CWD to find
/// the root project config. This ensures modules are resolved correctly when
/// checking files inside subdirectories of a project.
fn loadProjectConfig(allocator: Allocator, project_config: *Kira.ProjectConfig, path: []const u8) void {
    if (std.fs.path.dirname(path)) |dir| {
        _ = project_config.loadFromDirectory(allocator, dir) catch {};
    }
    // If file's directory config is a subpackage (no version), restart from CWD
    if (!project_config.isLoaded() or project_config.package_version == null) {
        project_config.deinit(allocator);
        project_config.* = Kira.ProjectConfig.init();
        _ = project_config.loadFromDirectory(allocator, ".") catch {};
    }
}

/// Buffer for storing user arguments (static to preserve lifetime)
var user_args_buffer: [256][]const u8 = undefined;
var user_args_count: usize = 0;

fn parseArgs(raw_args: [][:0]u8) !Args {
    var args_iter = compat.argsIter(raw_args);
    _ = args_iter.skip(); // Skip program name

    var result = Args{
        .mode = .repl,
        .file_path = null,
        .show_tokens = false,
        .show_ast = false,
        .no_color = false,
        .fmt_check = false,
        .output_path = null,
        .init_name = null,
        .user_args = &.{},
        .bench_json = false,
        .bench_iterations = 0,
        .coverage = false,
        .coverage_json = false,
        .lib_mode = false,
        .emit_header = false,
        .emit_manifest = false,
    };

    user_args_count = 0;
    var file_path_seen = false;

    while (args_iter.next()) |arg| {
        // If we've seen the file path, collect remaining as user args
        if (file_path_seen) {
            if (user_args_count < user_args_buffer.len) {
                user_args_buffer[user_args_count] = arg;
                user_args_count += 1;
            } else {
                const stderr = compat.File.stderr();
                stderr.writeAll("Warning: too many arguments, excess arguments ignored\n") catch {};
            }
            continue;
        }

        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.mode = .help;
            return result;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            result.mode = .version_info;
            return result;
        } else if (std.mem.eql(u8, arg, "run")) {
            result.mode = .run;
            if (args_iter.next()) |path| {
                result.file_path = path;
                file_path_seen = true;
            }
        } else if (std.mem.eql(u8, arg, "check")) {
            result.mode = .check;
            if (args_iter.next()) |path| {
                result.file_path = path;
                file_path_seen = true;
            }
        } else if (std.mem.eql(u8, arg, "fmt")) {
            result.mode = .fmt;
            // Look for --check flag and file path
            while (args_iter.next()) |fmt_arg| {
                if (std.mem.eql(u8, fmt_arg, "--check")) {
                    result.fmt_check = true;
                } else if (!std.mem.startsWith(u8, fmt_arg, "-")) {
                    result.file_path = fmt_arg;
                    file_path_seen = true;
                    break;
                }
            }
        } else if (std.mem.eql(u8, arg, "build")) {
            result.mode = .build;
            // Look for --output, --lib, --emit-header flags and file path
            while (args_iter.next()) |build_arg| {
                if (std.mem.eql(u8, build_arg, "--output") or std.mem.eql(u8, build_arg, "-o")) {
                    if (args_iter.next()) |out_path| {
                        result.output_path = out_path;
                    }
                } else if (std.mem.eql(u8, build_arg, "--lib")) {
                    result.lib_mode = true;
                } else if (std.mem.eql(u8, build_arg, "--emit-header")) {
                    result.emit_header = true;
                } else if (std.mem.eql(u8, build_arg, "--manifest")) {
                    result.emit_manifest = true;
                } else if (!std.mem.startsWith(u8, build_arg, "-")) {
                    result.file_path = build_arg;
                    file_path_seen = true;
                    break;
                }
            }
        } else if (std.mem.eql(u8, arg, "doc")) {
            result.mode = .doc;
            while (args_iter.next()) |doc_arg| {
                if (std.mem.eql(u8, doc_arg, "--output") or std.mem.eql(u8, doc_arg, "-o")) {
                    if (args_iter.next()) |out_path| {
                        result.output_path = out_path;
                    }
                } else if (!std.mem.startsWith(u8, doc_arg, "-")) {
                    result.file_path = doc_arg;
                }
            }
            return result;
        } else if (std.mem.eql(u8, arg, "init")) {
            result.mode = .init;
            // Look for --name flag
            while (args_iter.next()) |init_arg| {
                if (std.mem.eql(u8, init_arg, "--name") or std.mem.eql(u8, init_arg, "-n")) {
                    if (args_iter.next()) |name| {
                        result.init_name = name;
                    }
                }
            }
            return result;
        } else if (std.mem.eql(u8, arg, "lsp")) {
            result.mode = .lsp;
            return result;
        } else if (std.mem.eql(u8, arg, "test")) {
            result.mode = .test_cmd;
            while (args_iter.next()) |test_arg| {
                if (std.mem.eql(u8, test_arg, "--coverage")) {
                    result.coverage = true;
                } else if (std.mem.eql(u8, test_arg, "--coverage-json")) {
                    result.coverage = true;
                    result.coverage_json = true;
                } else if (!std.mem.startsWith(u8, test_arg, "-")) {
                    result.file_path = test_arg;
                    file_path_seen = true;
                    break;
                } else {
                    return error.UnknownOption;
                }
            }
        } else if (std.mem.eql(u8, arg, "bench")) {
            result.mode = .bench_cmd;
            while (args_iter.next()) |bench_arg| {
                if (std.mem.eql(u8, bench_arg, "--json")) {
                    result.bench_json = true;
                } else if (std.mem.eql(u8, bench_arg, "--iterations") or std.mem.eql(u8, bench_arg, "-n")) {
                    if (args_iter.next()) |n_str| {
                        result.bench_iterations = std.fmt.parseInt(u32, n_str, 10) catch {
                            const err_stderr = compat.File.stderr();
                            err_stderr.writeAll("Error: --iterations requires a positive integer\n") catch {};
                            return error.InvalidArgument;
                        };
                    }
                } else if (!std.mem.startsWith(u8, bench_arg, "-")) {
                    result.file_path = bench_arg;
                    file_path_seen = true;
                    break;
                } else {
                    return error.UnknownOption;
                }
            }
        } else if (std.mem.eql(u8, arg, "--tokens")) {
            result.show_tokens = true;
        } else if (std.mem.eql(u8, arg, "--ast")) {
            result.show_ast = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            result.no_color = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            // Bare file path - treat as run
            result.mode = .run;
            result.file_path = arg;
            file_path_seen = true;
        } else {
            return error.UnknownOption;
        }
    }

    // Set user_args slice to the collected args
    result.user_args = user_args_buffer[0..user_args_count];

    return result;
}

fn printHelp() void {
    const stdout = compat.File.stdout();
    stdout.writeAll(
        \\Kira Programming Language v
    ++ version ++
        \\
        \\
        \\A functional programming language with explicit types, explicit effects, and no surprises.
        \\
        \\Usage: kira [command] [options] [file]
        \\
        \\Commands:
        \\  run <file.ki>     Run a Kira program
        \\  build <file.ki>   Compile to C (--lib for library, --emit-header/--manifest)
        \\  check <file.ki>   Type-check a program without running
        \\  fmt <file.ki>     Format a Kira source file
        \\  test <file.ki>    Run tests in a file
        \\  bench <file.ki>   Run benchmarks in a file
        \\  doc [path]        Generate API documentation for a file or project
        \\  init              Initialize a new Kira project
        \\  lsp               Start the LSP server
        \\  (no command)      Start the interactive REPL
        \\
        \\Options:
        \\  -h, --help        Show this help message
        \\  -v, --version     Show version information
        \\  --tokens          Show token stream (debug)
        \\  --ast             Show AST (debug)
        \\  --no-color        Disable colored output
        \\  -o, --output      (build/doc) Output file path or directory
        \\  --lib             (build) Library mode: emit .c, .h, and .kl
        \\  --emit-header     (build) Emit .h and .kl only (no codegen)
        \\  --manifest        (build) Emit JSON type manifest only (no codegen)
        \\  --check           (fmt) Check formatting without modifying
        \\  -n, --name        (init) Project name (default: directory name)
        \\  --coverage        (test) Show coverage report after tests
        \\  --coverage-json   (test) Emit JSON coverage report
        \\  --json            (bench) Emit JSON output for CI ingestion
        \\  --iterations N    (bench) Number of iterations per benchmark
        \\
        \\REPL Commands:
        \\  :help, :h         Show REPL help
        \\  :quit, :q         Exit the REPL
        \\  :type <expr>      Show the type of an expression
        \\  :load <file>      Load a .ki file
        \\  :clear            Clear the REPL environment
        \\  :tokens           Toggle token display mode
        \\
        \\Examples:
        \\  kira run hello.ki     Run a program
        \\  kira build hello.ki   Compile to hello.c
        \\  kira build --lib m.ki Build library (m.c, m.h, m.kl, m.json)
        \\  kira check lib.ki     Type-check without running
        \\  kira fmt hello.ki     Format a source file
        \\  kira fmt --check .    Check formatting
        \\  kira doc src/main.ki  Generate Markdown for one file
        \\  kira doc .            Generate project docs from kira.toml
        \\  kira bench bench.ki   Run benchmarks in a file
        \\  kira bench --json .   JSON output for CI
        \\  kira init             Initialize project in current directory
        \\  kira init --name app  Initialize with custom name
        \\  kira                  Start REPL
        \\
    ) catch {};
}

fn printVersion() void {
    const stdout = compat.File.stdout();
    stdout.writeAll("Kira Programming Language v" ++ version ++ "\n") catch {};
}

/// Generate documentation for a Kira source file or project.
fn docPath(allocator: Allocator, path: []const u8, output_path: ?[]const u8) !void {
    const path_kind = try classifyDocPath(path);

    switch (path_kind) {
        .source_file => try docFile(allocator, path, output_path),
        .directory => try docProject(allocator, path, output_path),
        .project_file => {
            const root = std.fs.path.dirname(path) orelse ".";
            try docProject(allocator, root, output_path);
        },
    }
}

const DocPathKind = enum {
    source_file,
    directory,
    project_file,
};

fn classifyDocPath(path: []const u8) !DocPathKind {
    if (std.mem.endsWith(u8, path, ".ki")) {
        return .source_file;
    }
    if (std.mem.eql(u8, std.fs.path.basename(path), "kira.toml")) {
        return .project_file;
    }

    if (compat.cwd().openDir(path, .{})) |opened_dir| {
        var dir = opened_dir;
        dir.close();
        return .directory;
    } else |_| {}

    _ = compat.cwd().statFile(path) catch return error.FileNotFound;

    return error.UnsupportedFileType;
}

/// Generate Markdown documentation for a Kira source file.
fn docFile(allocator: Allocator, path: []const u8, output_path: ?[]const u8) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    // Read the file
    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    // Parse
    var program = Kira.parse(allocator, source) catch {
        stderr.writeAll("Error: failed to parse file\n") catch {};
        return error.ParseError;
    };
    defer program.deinit();

    // Generate documentation
    const markdown = Kira.doc_gen.generateMarkdown(allocator, &program) catch {
        stderr.writeAll("Error: failed to generate documentation\n") catch {};
        return error.DocGenError;
    };
    defer allocator.free(markdown);

    if (output_path) |out| {
        // Write to file
        const file = compat.cwd().createFile(out, .{}) catch {
            stderr.writeAll("Error: could not create output file\n") catch {};
            return error.WriteError;
        };
        defer file.close();
        file.writeAll(markdown) catch {
            stderr.writeAll("Error: could not write output file\n") catch {};
            return error.WriteError;
        };

        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Documentation written to {s}\n", .{out}) catch return;
        stdout.writeAll(msg) catch {};
    } else {
        // Write to stdout
        stdout.writeAll(markdown) catch {};
    }
}

fn docProject(allocator: Allocator, path: []const u8, output_path: ?[]const u8) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);

    const loaded = project_config.loadFromDirectory(allocator, path) catch false;
    if (!loaded or !project_config.isLoaded()) {
        stderr.writeAll("Error: could not find kira.toml for project docs\n") catch {};
        stderr.writeAll("Usage: kira doc <file.ki>        Generate docs for one file\n") catch {};
        stderr.writeAll("       kira doc <directory>      Generate project docs (requires kira.toml)\n") catch {};
        return error.FileNotFound;
    }

    const project_root = project_config.project_root orelse path;
    const docs_output_dir = if (output_path) |out|
        try allocator.dupe(u8, out)
    else
        try std.fs.path.join(allocator, &.{ project_root, "docs", "api" });
    defer allocator.free(docs_output_dir);

    makePathAny(docs_output_dir) catch {
        stderr.writeAll("Error: could not create docs output directory\n") catch {};
        return error.WriteError;
    };

    var modules = std.ArrayListUnmanaged(Kira.doc_gen.ModuleDoc).empty;
    defer {
        for (modules.items) |*module_doc| {
            module_doc.deinit(allocator);
        }
        modules.deinit(allocator);
    }

    var module_names = std.ArrayListUnmanaged([]const u8).empty;
    defer module_names.deinit(allocator);

    var config_iter = project_config.modules.iterator();
    while (config_iter.next()) |entry| {
        try module_names.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, module_names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    for (module_names.items) |module_name| {
        const full_path = project_config.getFullModulePath(allocator, module_name) orelse continue;
        defer allocator.free(full_path);

        const source = loadFileContent(allocator, stderr, full_path) orelse {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Warning: could not read module '{s}' at {s}, skipping\n", .{ module_name, full_path }) catch "Warning: could not read module file, skipping\n";
            stderr.writeAll(msg) catch {};
            continue;
        };
        defer allocator.free(source);

        var program = Kira.parse(allocator, source) catch {
            stderr.writeAll("Error: failed to parse project module while generating docs\n") catch {};
            return error.ParseError;
        };
        defer program.deinit();

        program.source_path = full_path;

        var module_doc = Kira.doc_gen.collectModuleDocs(allocator, &program) catch {
            stderr.writeAll("Error: failed to collect module documentation\n") catch {};
            return error.DocGenError;
        };
        errdefer module_doc.deinit(allocator);

        const markdown = Kira.doc_gen.renderModuleMarkdown(allocator, module_doc) catch {
            stderr.writeAll("Error: failed to render module documentation\n") catch {};
            return error.DocGenError;
        };
        defer allocator.free(markdown);

        const page_name = try Kira.doc_gen.modulePageFileName(allocator, module_doc.module_path);
        defer allocator.free(page_name);
        const page_path = try std.fs.path.join(allocator, &.{ docs_output_dir, page_name });
        defer allocator.free(page_path);

        try writeFileContents(page_path, markdown);
        try modules.append(allocator, module_doc);
    }

    var project_docs = Kira.doc_gen.ProjectDocs{
        .package_name = if (project_config.package_name) |name| try allocator.dupe(u8, name) else null,
        .modules = try modules.toOwnedSlice(allocator),
    };
    modules = .empty;
    defer project_docs.deinit(allocator);

    const index_markdown = Kira.doc_gen.renderProjectIndexMarkdown(allocator, project_docs) catch {
        stderr.writeAll("Error: failed to render project docs index\n") catch {};
        return error.DocGenError;
    };
    defer allocator.free(index_markdown);

    const search_json = Kira.doc_gen.generateSearchIndexJson(allocator, project_docs) catch {
        stderr.writeAll("Error: failed to render project docs search index\n") catch {};
        return error.DocGenError;
    };
    defer allocator.free(search_json);

    const index_path = try std.fs.path.join(allocator, &.{ docs_output_dir, "index.md" });
    defer allocator.free(index_path);
    const search_index_path = try std.fs.path.join(allocator, &.{ docs_output_dir, "search-index.json" });
    defer allocator.free(search_index_path);

    try writeFileContents(index_path, index_markdown);
    try writeFileContents(search_index_path, search_json);

    var summary_buf: [512]u8 = undefined;
    const summary = std.fmt.bufPrint(
        &summary_buf,
        "Project documentation written to {s} ({d} module pages)\n",
        .{ docs_output_dir, project_docs.modules.len },
    ) catch "Project documentation generated\n";
    try stdout.writeAll(summary);
}

fn writeFileContents(path: []const u8, contents: []const u8) !void {
    // compat.cwd() uses AT_FDCWD which ignores dirfd for absolute paths, so
    // a single code path handles both absolute and relative inputs.
    const file = compat.cwd().createFile(path, .{}) catch return error.WriteError;
    defer file.close();
    file.writeAll(contents) catch return error.WriteError;
}

fn makePathAny(path: []const u8) !void {
    try compat.cwd().makePath(path);
}

/// Initialize a new Kira project in the current directory.
fn initProject(allocator: Allocator, custom_name: ?[]const u8) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();
    const cwd = compat.cwd();

    // Determine project name: --name flag, or current directory name
    const project_name_owned = custom_name == null;
    const project_name = if (custom_name) |name|
        name
    else blk: {
        const cwd_path = cwd.realpathAlloc(allocator, ".") catch {
            stderr.writeAll("Error: could not determine current directory\n") catch {};
            return error.InitFailed;
        };
        defer allocator.free(cwd_path);
        break :blk allocator.dupe(u8, std.fs.path.basename(cwd_path)) catch return error.InitFailed;
    };
    defer if (project_name_owned) allocator.free(project_name);

    // Check if kira.toml already exists
    cwd.access("kira.toml", .{}) catch |err| {
        if (err != error.FileNotFound) {
            stderr.writeAll("Error: could not check for existing kira.toml\n") catch {};
            return error.InitFailed;
        }
        // FileNotFound is expected — proceed
        return initProjectFiles(allocator, stdout, stderr, cwd, project_name);
    };

    // kira.toml exists — don't overwrite
    stderr.writeAll("Error: kira.toml already exists in this directory\n") catch {};
    stderr.writeAll("Use a different directory or remove the existing kira.toml\n") catch {};
    return error.InitFailed;
}

const InitError = error{
    InitFailed,
    OutOfMemory,
};

fn initProjectFiles(allocator: Allocator, stdout: compat.File, stderr: compat.File, cwd: compat.Dir, project_name: []const u8) InitError!void {
    _ = stderr;

    // Create kira.toml
    const toml_content = std.fmt.allocPrint(allocator,
        \\[package]
        \\name = "{s}"
        \\version = "0.1.0"
        \\description = ""
        \\license = ""
        \\authors = []
        \\
        \\[dependencies]
        \\
        \\[modules]
        \\main = "src/main.ki"
        \\
    , .{project_name}) catch return error.OutOfMemory;
    defer allocator.free(toml_content);

    const toml_file = cwd.createFile("kira.toml", .{ .exclusive = true }) catch return error.InitFailed;
    defer toml_file.close();
    toml_file.writeAll(toml_content) catch return error.InitFailed;

    // Create src/ directory
    cwd.makeDir("src") catch |err| {
        if (err != error.PathAlreadyExists) return error.InitFailed;
    };

    // Create src/main.ki
    const main_content =
        \\// Welcome to Kira!
        \\// A functional language with explicit types, explicit effects, and no surprises.
        \\
        \\let main: fn() -> string = fn() -> string {
        \\    "Hello, Kira!"
        \\}
        \\
    ;

    const main_file = cwd.createFile("src/main.ki", .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) {
            // src/main.ki already exists — skip it
            writeInitSummary(stdout, project_name, false);
            return;
        }
        return error.InitFailed;
    };
    defer main_file.close();
    main_file.writeAll(main_content) catch return error.InitFailed;

    // Create .gitignore
    const gitignore_content =
        \\# Build output
        \\zig-out/
        \\zig-cache/
        \\.zig-cache/
        \\
        \\# Generated C files
        \\*.c
        \\
        \\# Executables
        \\*.o
        \\*.out
        \\
        \\# Kira cache
        \\.kira/
        \\
    ;

    // Don't fail if .gitignore already exists — just skip it
    if (cwd.createFile(".gitignore", .{ .exclusive = true })) |gitignore_file| {
        defer gitignore_file.close();
        gitignore_file.writeAll(gitignore_content) catch {};
    } else |_| {}

    writeInitSummary(stdout, project_name, true);
}

fn writeInitSummary(stdout: compat.File, project_name: []const u8, created_main: bool) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Created new Kira project '{s}'\n", .{project_name}) catch return;
    stdout.writeAll(msg) catch {};
    stdout.writeAll("\n  kira.toml\n") catch {};
    if (created_main) {
        stdout.writeAll("  src/main.ki\n") catch {};
    }
    stdout.writeAll("  .gitignore\n") catch {};
    stdout.writeAll("\nRun 'kira run src/main.ki' to get started.\n") catch {};
}

/// Run a Kira source file
fn runFile(allocator: Allocator, path: []const u8, silent: bool, user_args: []const []const u8, use_color: bool) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    // Read the file
    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    // Parse with detailed error information
    var parse_result = Kira.parseWithErrors(allocator, source);
    const renderer = Kira.diagnostic.DiagnosticRenderer.init(source, path, use_color);

    if (parse_result.hasErrors()) {
        defer parse_result.deinit();
        for (parse_result.errors) |err| {
            renderParseError(stderr, renderer, err) catch {};
        }
        return error.ParseError;
    }

    var program = parse_result.program orelse {
        parse_result.deinit();
        try stderr.writeAll("error[parse]: Unknown parse error\n");
        return error.ParseError;
    };
    // Transfer ownership - clear from result so it won't be deinited
    parse_result.program = null;
    if (parse_result.error_arena) |*arena| {
        arena.deinit();
    }
    defer program.deinit();

    // Create symbol table
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Load project configuration (kira.toml) with CWD fallback for subpackages
    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);
    loadProjectConfig(allocator, &project_config, path);

    // Create module loader for cross-file imports with config
    var loader = Kira.ModuleLoader.initWithConfig(allocator, &table, if (project_config.isLoaded()) &project_config else null);
    defer loader.deinit();

    // Add search paths: current directory, parent directory, and directory containing the main file
    loader.addSearchPath(".") catch {};

    if (std.fs.path.dirname(path)) |dir| {
        if (std.fs.path.dirname(dir)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                loader.addSearchPath(parent) catch {};
            }
        }
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            loader.addSearchPath(dir) catch {};
        }
    }

    if (project_config.project_root) |root| {
        loader.addSearchPath(root) catch {};
    }

    // Resolve symbols (using loader for cross-file imports)
    var resolver = Kira.Resolver.initWithLoader(allocator, &table, &loader);
    defer resolver.deinit();

    resolver.resolve(&program) catch {
        for (loader.getErrors()) |load_err| {
            try formatModuleError(stderr, load_err, source, path);
        }
        for (resolver.getDiagnostics()) |diag| {
            renderResolverDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, &table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.TypeCheckError;
    };

    // Check for warnings even on success
    const diagnostics = checker.getDiagnostics();
    for (diagnostics) |diag| {
        if (diag.kind == .warning or diag.kind == .hint) {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
    }

    // Create interpreter
    var interp = Kira.Interpreter.init(allocator, &table);
    defer interp.deinit();

    // Register built-in functions and standard library
    // Use arena allocator so Value allocations are freed with the interpreter
    const arena_alloc = interp.arenaAlloc();
    try Kira.interpreter_mod.registerBuiltins(arena_alloc, &interp.global_env);
    try Kira.interpreter_mod.registerStdlib(arena_alloc, &interp.global_env);
    interp.registerBuiltinMethods();

    // Set environment arguments for std.env.args()
    if (user_args.len > 0) {
        const env_args = Kira.interpreter_mod.stdlib.env_mod.convertArgsToValues(arena_alloc, user_args) catch null;
        if (env_args) |args_values| {
            interp.setEnvArgs(args_values);
        }
    }

    // Register declarations from loaded modules with per-module environments.
    // Each module gets its own environment (child of global_env) so that:
    //   - Module functions resolve symbols through their own import chain
    //   - Name collisions between modules don't cause silent overwrites
    //   - Transitive imports work correctly at runtime
    const Environment = Kira.interpreter_mod.Environment;
    const arena_alloc2 = interp.arenaAlloc();

    // Map from module key to its per-module environment
    var module_envs = std.StringHashMapUnmanaged(*Environment).empty;

    // Pass 1: Create per-module environments, register declarations and exports.
    // All modules must have exports registered before processing any imports.
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;

                // Create per-module environment as child of global_env
                const module_env = arena_alloc2.create(Environment) catch continue;
                module_env.* = Environment.initWithParent(arena_alloc2, &interp.global_env);
                module_envs.put(arena_alloc2, module_key, module_env) catch continue;

                // Register declarations in the module environment.
                // Functions get captured_env = module_env, so they resolve
                // symbols through the module's own scope chain.
                for (mod_program.declarations) |*mod_decl| {
                    if (mod_decl.kind == .function_decl) {
                        if (mod_decl.name()) |decl_name| {
                            if (std.mem.eql(u8, decl_name, "main")) continue;
                        }
                    }
                    if (mod_decl.kind != .module_decl and mod_decl.kind != .import_decl) {
                        interp.registerDeclaration(mod_decl, module_env) catch {};
                    }
                }

                // Register module exports for import resolution (with module_env
                // as captured_env so imported functions use the correct scope)
                interp.registerModuleExports(
                    module_key,
                    mod_program.declarations,
                    module_env,
                ) catch |err| {
                    var buf: [512]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "Warning: Failed to register exports for module '{s}': {}\n", .{ module_key, err }) catch "Warning: Module export registration failed\n";
                    stderr.writeAll(msg) catch {};
                };

                // Register the module namespace with its proper path
                var path_segments = std.ArrayListUnmanaged([]const u8).empty;
                defer path_segments.deinit(allocator);

                var path_iter = std.mem.splitScalar(u8, module_key, '.');
                while (path_iter.next()) |segment| {
                    path_segments.append(allocator, segment) catch break;
                }

                if (path_segments.items.len > 0) {
                    interp.registerModuleNamespace(
                        path_segments.items,
                        mod_program.declarations,
                        module_env,
                    ) catch {};
                }

                // Backward compat: copy bindings to global_env so the main
                // program can access module symbols without explicit imports.
                // The function values retain captured_env = module_env.
                var binding_iter = module_env.bindings.iterator();
                while (binding_iter.next()) |b_entry| {
                    interp.global_env.define(
                        b_entry.key_ptr.*,
                        b_entry.value_ptr.value,
                        b_entry.value_ptr.is_mutable,
                    ) catch {};
                }
            }
        }
    }

    // Pass 2: Process each module's imports in its own environment.
    // Now that all module exports are registered, import resolution works
    // across module boundaries (including transitive imports).
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;
                if (module_envs.get(module_key)) |module_env| {
                    for (mod_program.imports) |import_decl| {
                        interp.processImport(&import_decl, module_env) catch {};
                    }
                }
            }
        }
    }

    // Interpret the main program
    const result = interp.interpret(&program) catch |err| {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Runtime error: {}\n", .{err}) catch "Runtime error\n";
        try stderr.writeAll(msg);
        // Print error context if available
        if (interp.getErrorContext()) |context| {
            var ctx_buf: [512]u8 = undefined;
            const ctx_msg = std.fmt.bufPrint(&ctx_buf, "  {s}\n", .{context}) catch "";
            try stderr.writeAll(ctx_msg);
        }
        return error.RuntimeError;
    };

    // Print result if not silent and there's a value
    if (!silent) {
        if (result) |val| {
            if (val != .void) {
                var buf: [1024]u8 = undefined;
                const output = formatValue(val, &buf);
                try stdout.writeAll(output);
                try stdout.writeAll("\n");
            }
        }
    }
}

/// Check (type-check) a file without running it
fn checkFile(allocator: Allocator, path: []const u8, use_color: bool) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    var parse_result = Kira.parseWithErrors(allocator, source);
    const renderer = Kira.diagnostic.DiagnosticRenderer.init(source, path, use_color);

    if (parse_result.hasErrors()) {
        defer parse_result.deinit();
        for (parse_result.errors) |err| {
            renderParseError(stderr, renderer, err) catch {};
        }
        return error.ParseError;
    }

    var program = parse_result.program orelse {
        parse_result.deinit();
        try stderr.writeAll("error[parse]: Unknown parse error\n");
        return error.ParseError;
    };
    parse_result.program = null;
    if (parse_result.error_arena) |*arena| {
        arena.deinit();
    }
    defer program.deinit();

    // Create symbol table
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Load project configuration (kira.toml)
    // Load project configuration (kira.toml) with CWD fallback for subpackages
    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);
    loadProjectConfig(allocator, &project_config, path);

    // Create module loader for cross-file imports with config
    var loader = Kira.ModuleLoader.initWithConfig(allocator, &table, if (project_config.isLoaded()) &project_config else null);
    defer loader.deinit();

    // Add search paths: current directory, parent directory, and directory containing the main file
    loader.addSearchPath(".") catch {};

    if (std.fs.path.dirname(path)) |dir| {
        if (std.fs.path.dirname(dir)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                loader.addSearchPath(parent) catch {};
            }
        }
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            loader.addSearchPath(dir) catch {};
        }
    }

    // If we have a project config, also add project root as a search path
    if (project_config.project_root) |root| {
        loader.addSearchPath(root) catch {};
    }

    // Resolve symbols (using loader for cross-file imports)
    var resolver = Kira.Resolver.initWithLoader(allocator, &table, &loader);
    defer resolver.deinit();

    resolver.resolve(&program) catch {
        for (loader.getErrors()) |load_err| {
            try formatModuleError(stderr, load_err, source, path);
        }
        for (resolver.getDiagnostics()) |diag| {
            renderResolverDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, &table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.TypeCheckError;
    };

    // Print any warnings
    const diagnostics = checker.getDiagnostics();
    var warning_count: usize = 0;
    for (diagnostics) |diag| {
        if (diag.kind == .warning) {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
            warning_count += 1;
        }
    }

    // Success message
    var buf: [256]u8 = undefined;
    if (warning_count > 0) {
        const msg = std.fmt.bufPrint(&buf, "Check passed with {d} warning(s): {s}\n", .{ warning_count, path }) catch "Check passed with warnings\n";
        try stdout.writeAll(msg);
    } else {
        const msg = std.fmt.bufPrint(&buf, "Check passed: {s}\n", .{path}) catch "Check passed\n";
        try stdout.writeAll(msg);
    }
}

/// Build a Kira source file to C (and optionally .h/.kl for library mode).
fn buildFile(allocator: Allocator, path: []const u8, output_path: ?[]const u8, use_color: bool, lib_mode: bool, emit_header: bool, emit_manifest: bool) !void {
    return buildFileWithIO(allocator, path, output_path, use_color, lib_mode, emit_header, emit_manifest, compat.File.stdout(), compat.File.stderr());
}

fn buildFileWithIO(allocator: Allocator, path: []const u8, output_path: ?[]const u8, use_color: bool, lib_mode: bool, emit_header: bool, emit_manifest: bool, stdout: compat.File, stderr: compat.File) !void {
    // Warn about conflicting flags
    if (emit_header and emit_manifest) {
        stderr.writeAll("warning: --emit-header and --manifest are mutually exclusive; using --emit-header\n") catch {};
    }
    if (emit_header and lib_mode) {
        stderr.writeAll("warning: --emit-header overrides --lib (no C codegen)\n") catch {};
    }
    if (emit_manifest and lib_mode) {
        stderr.writeAll("warning: --manifest overrides --lib (no C codegen)\n") catch {};
    }

    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    // Parse
    var parse_result = Kira.parseWithErrors(allocator, source);
    const renderer = Kira.diagnostic.DiagnosticRenderer.init(source, path, use_color);

    if (parse_result.hasErrors()) {
        defer parse_result.deinit();
        for (parse_result.errors) |err| {
            renderParseError(stderr, renderer, err) catch {};
        }
        return error.ParseError;
    }

    var program = parse_result.program orelse {
        parse_result.deinit();
        try stderr.writeAll("error[parse]: Unknown parse error\n");
        return error.ParseError;
    };
    parse_result.program = null;
    if (parse_result.error_arena) |*arena| {
        arena.deinit();
    }
    defer program.deinit();

    // Resolve
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Load project configuration (kira.toml) with CWD fallback for subpackages
    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);
    loadProjectConfig(allocator, &project_config, path);

    var loader = Kira.ModuleLoader.initWithConfig(allocator, &table, if (project_config.isLoaded()) &project_config else null);
    defer loader.deinit();

    loader.addSearchPath(".") catch {};
    if (std.fs.path.dirname(path)) |dir| {
        if (std.fs.path.dirname(dir)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                loader.addSearchPath(parent) catch {};
            }
        }
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            loader.addSearchPath(dir) catch {};
        }
    }
    if (project_config.project_root) |root| {
        loader.addSearchPath(root) catch {};
    }

    var resolver = Kira.Resolver.initWithLoader(allocator, &table, &loader);
    defer resolver.deinit();

    resolver.resolve(&program) catch {
        for (loader.getErrors()) |load_err| {
            try formatModuleError(stderr, load_err, source, path);
        }
        for (resolver.getDiagnostics()) |diag| {
            renderResolverDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, &table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.TypeCheckError;
    };

    // Lower to IR
    var lowerer = Kira.IRLowerer.init(allocator);
    defer lowerer.deinit();

    // Collect loaded modules for cross-module lowering
    var module_infos = std.ArrayListUnmanaged(Kira.IRLowerer.ModuleInfo).empty;
    defer module_infos.deinit(allocator);
    {
        var loaded_iter = loader.loadedModulesIterator();
        while (loaded_iter.next()) |entry| {
            if (entry.value_ptr.program) |prog| {
                module_infos.append(allocator, .{
                    .module_path = entry.key_ptr.*,
                    .program = prog,
                }) catch {};
            }
        }
    }

    const lower_result = if (module_infos.items.len > 0)
        lowerer.lowerWithModules(&program, module_infos.items)
    else
        lowerer.lower(&program);
    var ir_module = lower_result catch |err| {
        if (lowerer.getErrorContext()) |ctx| {
            renderer.render(stderr, .{
                .message = ctx.message,
                .span = ctx.span,
                .severity = .err,
            }) catch {};
        } else {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "error[ir]: IR lowering failed: {}\n", .{err}) catch "error[ir]: IR lowering failed\n";
            stderr.writeAll(msg) catch {};
        }
        return error.CompileError;
    };
    defer ir_module.deinit();

    // Compute base path for output files (strip .ki extension).
    // base_buf is shared across writeHeaderFile/writeKlarFile/writeManifestFile —
    // each helper writes its path, consumes it within scope, then returns.
    var base_buf: [512]u8 = undefined;
    const base_path = if (std.mem.endsWith(u8, path, ".ki"))
        path[0 .. path.len - 3]
    else
        path;

    // Derive module name from base path (filename without directory)
    const module_name = if (std.fs.path.basename(base_path).len > 0)
        std.fs.path.basename(base_path)
    else
        "output";

    // Check [exports] config: if exports are configured, only generate interop
    // files for modules in the list. An empty exports list means no restriction.
    const exports = project_config.getExports();
    const exports_configured = exports.len > 0;
    const module_exported = !exports_configured or project_config.isExported(module_name);

    // --emit-header: generate .h and .kl only, skip codegen
    if (emit_header) {
        if (output_path != null) {
            stderr.writeAll("warning: --output is ignored with --emit-header\n") catch {};
        }
        if (!module_exported) {
            var buf2: [512]u8 = undefined;
            const skip_msg = std.fmt.bufPrint(&buf2, "Skipped: module '{s}' not in [exports]\n", .{module_name}) catch "Skipped: module not in [exports]\n";
            stdout.writeAll(skip_msg) catch {};
            return;
        }
        try writeHeaderFile(allocator, stderr, stdout, &ir_module, module_name, base_path, &base_buf);
        try writeKlarFile(allocator, stderr, stdout, &ir_module, base_path, &base_buf);
        return;
    }

    // --manifest: generate .json type manifest only, skip codegen
    if (emit_manifest) {
        if (output_path != null) {
            stderr.writeAll("warning: --output is ignored with --manifest\n") catch {};
        }
        if (!module_exported) {
            var buf2: [512]u8 = undefined;
            const skip_msg = std.fmt.bufPrint(&buf2, "Skipped: module '{s}' not in [exports]\n", .{module_name}) catch "Skipped: module not in [exports]\n";
            stdout.writeAll(skip_msg) catch {};
            return;
        }
        try writeManifestFile(allocator, stderr, stdout, &ir_module, module_name, base_path, &base_buf);
        return;
    }

    // Generate C code
    var codegen_gen = Kira.codegen.CCodeGen.init(allocator);
    defer codegen_gen.deinit();

    codegen_gen.generateModule(&ir_module) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "error[codegen]: Code generation failed: {}\n", .{err}) catch "error[codegen]: Code generation failed\n";
        stderr.writeAll(msg) catch {};
        return error.CompileError;
    };

    // Write C file
    const c_output = codegen_gen.getOutput();

    var c_path_buf: [512]u8 = undefined;
    const c_path = output_path orelse blk: {
        const c_name = std.fmt.bufPrint(&c_path_buf, "{s}.c", .{base_path}) catch {
            break :blk "output.c";
        };
        break :blk c_name;
    };

    const c_file = compat.cwd().createFile(c_path, .{}) catch {
        stderr.writeAll("error: could not create output file\n") catch {};
        return error.WriteError;
    };
    defer c_file.close();

    c_file.writeAll(c_output) catch {
        stderr.writeAll("error: could not write output file\n") catch {};
        return error.WriteError;
    };

    // In library mode, append typed C wrapper functions
    // (only if module is in [exports] or no [exports] configured)
    if (lib_mode and module_exported) {
        const wrappers = Kira.interop.klar.generateLibraryWrappers(allocator, &ir_module) catch {
            stderr.writeAll("error: could not generate library wrappers\n") catch {};
            // Delete partial .c file
            compat.cwd().deleteFile(c_path) catch {};
            return error.CompileError;
        };
        defer allocator.free(wrappers);
        c_file.writeAll(wrappers) catch {
            stderr.writeAll("error: could not write library wrappers\n") catch {};
            // Delete partial .c file
            compat.cwd().deleteFile(c_path) catch {};
            return error.WriteError;
        };
    }

    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Generated: {s}\n", .{c_path}) catch "Generated output\n";
    try stdout.writeAll(msg);

    // In library mode, also generate .h, .kl, and .json files
    // (only if module is in [exports] or no [exports] configured)
    if (lib_mode and module_exported) {
        try writeHeaderFile(allocator, stderr, stdout, &ir_module, module_name, base_path, &base_buf);
        try writeKlarFile(allocator, stderr, stdout, &ir_module, base_path, &base_buf);
        try writeManifestFile(allocator, stderr, stdout, &ir_module, module_name, base_path, &base_buf);
    }
}

fn writeHeaderFile(
    allocator: Allocator,
    stderr: compat.File,
    stdout: compat.File,
    ir_module: *const Kira.ir.Module,
    module_name: []const u8,
    base_path: []const u8,
    path_buf: *[512]u8,
) !void {
    const header = Kira.interop.klar.generateHeader(allocator, ir_module, module_name) catch {
        stderr.writeAll("error: could not generate header\n") catch {};
        return error.CompileError;
    };
    defer allocator.free(header);

    const h_path = std.fmt.bufPrint(path_buf, "{s}.h", .{base_path}) catch "output.h";

    const h_file = compat.cwd().createFile(h_path, .{}) catch {
        stderr.writeAll("error: could not create header file\n") catch {};
        return error.WriteError;
    };
    defer h_file.close();

    h_file.writeAll(header) catch {
        stderr.writeAll("error: could not write header file\n") catch {};
        return error.WriteError;
    };

    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Generated: {s}\n", .{h_path}) catch "Generated header\n";
    stdout.writeAll(msg) catch {};
}

fn writeKlarFile(
    allocator: Allocator,
    stderr: compat.File,
    stdout: compat.File,
    ir_module: *const Kira.ir.Module,
    base_path: []const u8,
    path_buf: *[512]u8,
) !void {
    const klar_block = Kira.interop.klar.generateKlarExternBlock(allocator, ir_module) catch {
        stderr.writeAll("error: could not generate Klar extern block\n") catch {};
        return error.CompileError;
    };
    defer allocator.free(klar_block);

    const kl_path = std.fmt.bufPrint(path_buf, "{s}.kl", .{base_path}) catch "output.kl";

    const kl_file = compat.cwd().createFile(kl_path, .{}) catch {
        stderr.writeAll("error: could not create Klar file\n") catch {};
        return error.WriteError;
    };
    defer kl_file.close();

    kl_file.writeAll(klar_block) catch {
        stderr.writeAll("error: could not write Klar file\n") catch {};
        return error.WriteError;
    };

    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Generated: {s}\n", .{kl_path}) catch "Generated Klar extern block\n";
    stdout.writeAll(msg) catch {};
}

fn writeManifestFile(
    allocator: Allocator,
    stderr: compat.File,
    stdout: compat.File,
    ir_module: *const Kira.ir.Module,
    module_name: []const u8,
    base_path: []const u8,
    path_buf: *[512]u8,
) !void {
    const manifest = Kira.interop.klar.generateManifestJSON(allocator, ir_module, module_name) catch {
        stderr.writeAll("error: could not generate manifest\n") catch {};
        return error.CompileError;
    };
    defer allocator.free(manifest);

    const json_path = std.fmt.bufPrint(path_buf, "{s}.json", .{base_path}) catch "output.json";

    const json_file = compat.cwd().createFile(json_path, .{}) catch {
        stderr.writeAll("error: could not create manifest file\n") catch {};
        return error.WriteError;
    };
    defer json_file.close();

    json_file.writeAll(manifest) catch {
        stderr.writeAll("error: could not write manifest file\n") catch {};
        return error.WriteError;
    };

    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Generated: {s}\n", .{json_path}) catch "Generated manifest\n";
    stdout.writeAll(msg) catch {};
}

/// Run tests in a Kira source file
fn testFile(allocator: Allocator, path: []const u8, user_args: []const []const u8, use_color: bool, enable_coverage: bool, coverage_json: bool) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    var parse_result = Kira.parseWithErrors(allocator, source);
    const renderer = Kira.diagnostic.DiagnosticRenderer.init(source, path, use_color);

    if (parse_result.hasErrors()) {
        defer parse_result.deinit();
        for (parse_result.errors) |err| {
            renderParseError(stderr, renderer, err) catch {};
        }
        return error.ParseError;
    }

    var program = parse_result.program orelse {
        parse_result.deinit();
        return error.ParseError;
    };
    parse_result.program = null;
    if (parse_result.error_arena) |*arena| {
        arena.deinit();
    }
    defer program.deinit();

    // Create symbol table and resolve
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Load project configuration (kira.toml) with CWD fallback for subpackages
    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);
    loadProjectConfig(allocator, &project_config, path);

    var loader = Kira.ModuleLoader.initWithConfig(allocator, &table, if (project_config.isLoaded()) &project_config else null);
    defer loader.deinit();
    loader.addSearchPath(".") catch {};
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            loader.addSearchPath(dir) catch {};
        }
    }
    if (project_config.project_root) |root| {
        loader.addSearchPath(root) catch {};
    }

    var resolver = Kira.Resolver.initWithLoader(allocator, &table, &loader);
    defer resolver.deinit();

    resolver.resolve(&program) catch {
        for (loader.getErrors()) |load_err| {
            try formatModuleError(stderr, load_err, source, path);
        }
        for (resolver.getDiagnostics()) |diag| {
            renderResolverDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, &table);
    defer checker.deinit();
    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.TypeCheckError;
    };

    // Create interpreter
    var interp = Kira.Interpreter.init(allocator, &table);
    defer interp.deinit();

    const arena_alloc = interp.arenaAlloc();
    try Kira.interpreter_mod.registerBuiltins(arena_alloc, &interp.global_env);
    try Kira.interpreter_mod.registerStdlib(arena_alloc, &interp.global_env);
    interp.registerBuiltinMethods();

    // Set up coverage tracking if requested
    var tracker = if (enable_coverage)
        Kira.CoverageTracker.init(allocator, source, path)
    else
        undefined;
    defer if (enable_coverage) tracker.deinit();

    if (enable_coverage) {
        tracker.collectCoverableLines(program.declarations);
        interp.coverage_tracker = &tracker;
    }

    // Set environment arguments for std.env.args()
    if (user_args.len > 0) {
        const env_args = Kira.interpreter_mod.stdlib.env_mod.convertArgsToValues(arena_alloc, user_args) catch null;
        if (env_args) |args_values| {
            interp.setEnvArgs(args_values);
        }
    }

    // Register declarations from loaded modules with per-module environments
    const TestEnv = Kira.interpreter_mod.Environment;
    const test_arena = interp.arenaAlloc();

    var test_module_envs = std.StringHashMapUnmanaged(*TestEnv).empty;

    // Pass 1: Create per-module environments and register declarations + exports
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;

                const module_env = test_arena.create(TestEnv) catch continue;
                module_env.* = TestEnv.initWithParent(test_arena, &interp.global_env);
                test_module_envs.put(test_arena, module_key, module_env) catch continue;

                for (mod_program.declarations) |*mod_decl| {
                    if (mod_decl.kind != .module_decl and mod_decl.kind != .import_decl) {
                        interp.registerDeclaration(mod_decl, module_env) catch {};
                    }
                }

                interp.registerModuleExports(module_key, mod_program.declarations, module_env) catch {};

                var path_segments = std.ArrayListUnmanaged([]const u8).empty;
                defer path_segments.deinit(allocator);
                var path_iter = std.mem.splitScalar(u8, entry.key_ptr.*, '.');
                while (path_iter.next()) |segment| {
                    path_segments.append(allocator, segment) catch continue;
                }
                if (path_segments.items.len > 0) {
                    interp.registerModuleNamespace(path_segments.items, mod_program.declarations, module_env) catch {};
                }

                // Backward compat: copy to global_env
                var binding_iter = module_env.bindings.iterator();
                while (binding_iter.next()) |b_entry| {
                    interp.global_env.define(b_entry.key_ptr.*, b_entry.value_ptr.value, b_entry.value_ptr.is_mutable) catch {};
                }
            }
        }
    }

    // Pass 2: Process module imports
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;
                if (test_module_envs.get(module_key)) |module_env| {
                    for (mod_program.imports) |import_decl| {
                        interp.processImport(&import_decl, module_env) catch {};
                    }
                }
            }
        }
    }

    // Register non-test declarations
    for (program.declarations) |*decl| {
        if (decl.kind != .test_decl) {
            interp.registerDeclaration(decl, &interp.global_env) catch {};
        }
    }

    // Collect and run tests
    var test_count: u32 = 0;
    var pass_count: u32 = 0;
    var fail_count: u32 = 0;

    try stdout.writeAll("\nRunning tests...\n\n");

    for (program.declarations) |*decl| {
        if (decl.kind == .test_decl) {
            const test_decl = decl.kind.test_decl;
            test_count += 1;

            var name_buf: [256]u8 = undefined;
            const test_name = std.fmt.bufPrint(&name_buf, "test \"{s}\"", .{test_decl.name}) catch test_decl.name;

            // Run the test body
            var test_passed = true;
            for (test_decl.body) |*stmt| {
                _ = interp.evalStatement(stmt, &interp.global_env) catch |err| {
                    test_passed = false;
                    var err_buf: [512]u8 = undefined;
                    const err_msg = std.fmt.bufPrint(&err_buf, "  FAIL: {s} - {}\n", .{ test_name, err }) catch "  FAIL\n";
                    try stderr.writeAll(err_msg);
                    break;
                };
            }

            if (test_passed) {
                pass_count += 1;
                var pass_buf: [256]u8 = undefined;
                const pass_msg = std.fmt.bufPrint(&pass_buf, "  PASS: {s}\n", .{test_name}) catch "  PASS\n";
                try stdout.writeAll(pass_msg);
            } else {
                fail_count += 1;
            }
        }
    }

    // Summary
    try stdout.writeAll("\n");
    var summary_buf: [256]u8 = undefined;
    if (fail_count == 0) {
        const summary = std.fmt.bufPrint(&summary_buf, "All {d} tests passed.\n", .{test_count}) catch "All tests passed.\n";
        try stdout.writeAll(summary);
    } else {
        const summary = std.fmt.bufPrint(&summary_buf, "{d} passed, {d} failed out of {d} tests.\n", .{ pass_count, fail_count, test_count }) catch "Some tests failed.\n";
        try stderr.writeAll(summary);

        // Still emit coverage report even if tests failed
        if (enable_coverage) {
            emitCoverageReport(&tracker, stdout, coverage_json);
        }
        return error.TestsFailed;
    }

    if (test_count == 0) {
        try stdout.writeAll("No tests found.\n");
    }

    // Emit coverage report
    if (enable_coverage) {
        emitCoverageReport(&tracker, stdout, coverage_json);
    }
}

fn emitCoverageReport(tracker: *const Kira.CoverageTracker, file: compat.File, json: bool) void {
    if (json) {
        tracker.emitJson(file) catch |err| {
            const stderr = compat.File.stderr();
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Warning: coverage JSON output error: {}\n", .{err}) catch "Warning: coverage output error\n";
            stderr.writeAll(msg) catch {};
        };
    } else {
        tracker.emitSummary(file) catch {};
        tracker.emitAnnotatedSource(file) catch {};
    }
}

/// Run benchmarks from a file or directory.
/// If path is a directory, discover .ki files under bench/ subdirectory.
fn benchPath(allocator: Allocator, path: []const u8, json_output: bool, requested_iterations: u32, use_color: bool) !void {
    const stderr = compat.File.stderr();

    // Check if path is a directory
    const stat = compat.cwd().statFile(path) catch {
        // Not a stat-able path — try as file directly
        return benchFile(allocator, path, json_output, requested_iterations, use_color);
    };

    if (stat.kind != .directory) {
        return benchFile(allocator, path, json_output, requested_iterations, use_color);
    }

    // Directory mode: look for bench/ subdirectory
    var bench_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bench_dir = std.fmt.bufPrint(&bench_dir_buf, "{s}/bench", .{path}) catch
        return error.PathTooLong;

    var dir = compat.cwd().openDir(bench_dir, .{ .iterate = true }) catch {
        var err_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "No bench/ directory found under '{s}'\n", .{path}) catch "No bench/ directory found\n";
        stderr.writeAll(msg) catch {};
        return error.NoBenchDir;
    };
    defer dir.close();

    var file_count: u32 = 0;
    var iter = dir.iterate();
    defer iter.deinit();
    while (iter.next() catch |err| {
        var err_buf2: [256]u8 = undefined;
        const err_msg = std.fmt.bufPrint(&err_buf2, "Error reading bench/ directory: {}\n", .{err}) catch "Error reading bench/ directory\n";
        stderr.writeAll(err_msg) catch {};
        return error.DirectoryReadError;
    }) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".ki")) continue;

        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = std.fmt.bufPrint(&file_path_buf, "{s}/bench/{s}", .{ path, entry.name }) catch continue;

        benchFile(allocator, file_path, json_output, requested_iterations, use_color) catch |err| {
            var err_buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "Error benchmarking '{s}': {}\n", .{ entry.name, err }) catch "Benchmark error\n";
            stderr.writeAll(msg) catch {};
        };
        file_count += 1;
    }

    if (file_count == 0) {
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "No .ki files found in '{s}'\n", .{bench_dir}) catch "No .ki files found in bench/\n";
        stderr.writeAll(msg) catch {};
    }
}

/// Run benchmarks in a Kira source file
fn benchFile(allocator: Allocator, path: []const u8, json_output: bool, requested_iterations: u32, use_color: bool) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    const source = loadFileContent(allocator, stderr, path) orelse return error.ReadError;
    defer allocator.free(source);

    var parse_result = Kira.parseWithErrors(allocator, source);
    const renderer = Kira.diagnostic.DiagnosticRenderer.init(source, path, use_color);

    if (parse_result.hasErrors()) {
        defer parse_result.deinit();
        for (parse_result.errors) |err| {
            renderParseError(stderr, renderer, err) catch {};
        }
        return error.ParseError;
    }

    var program = parse_result.program orelse {
        parse_result.deinit();
        return error.ParseError;
    };
    parse_result.program = null;
    if (parse_result.error_arena) |*arena| {
        arena.deinit();
    }
    defer program.deinit();

    // Create symbol table and resolve
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Load project configuration (kira.toml) with CWD fallback for subpackages
    var project_config = Kira.ProjectConfig.init();
    defer project_config.deinit(allocator);
    loadProjectConfig(allocator, &project_config, path);

    var loader = Kira.ModuleLoader.initWithConfig(allocator, &table, if (project_config.isLoaded()) &project_config else null);
    defer loader.deinit();
    loader.addSearchPath(".") catch {};
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            loader.addSearchPath(dir) catch {};
        }
    }
    if (project_config.project_root) |root| {
        loader.addSearchPath(root) catch {};
    }

    var resolver = Kira.Resolver.initWithLoader(allocator, &table, &loader);
    defer resolver.deinit();

    resolver.resolve(&program) catch {
        for (loader.getErrors()) |load_err| {
            try formatModuleError(stderr, load_err, source, path);
        }
        for (resolver.getDiagnostics()) |diag| {
            renderResolverDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, &table);
    defer checker.deinit();
    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            renderTypeCheckDiagnostic(stderr, renderer, diag) catch {};
        }
        return error.TypeCheckError;
    };

    // Create interpreter
    var interp = Kira.Interpreter.init(allocator, &table);
    defer interp.deinit();

    const arena_alloc = interp.arenaAlloc();
    try Kira.interpreter_mod.registerBuiltins(arena_alloc, &interp.global_env);
    try Kira.interpreter_mod.registerStdlib(arena_alloc, &interp.global_env);
    interp.registerBuiltinMethods();

    // Register declarations from loaded modules with per-module environments
    const BenchEnv = Kira.interpreter_mod.Environment;
    const bench_arena = interp.arenaAlloc();

    var bench_module_envs = std.StringHashMapUnmanaged(*BenchEnv).empty;

    // Pass 1: Create per-module environments and register declarations + exports
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;

                const module_env = bench_arena.create(BenchEnv) catch continue;
                module_env.* = BenchEnv.initWithParent(bench_arena, &interp.global_env);
                bench_module_envs.put(bench_arena, module_key, module_env) catch continue;

                for (mod_program.declarations) |*mod_decl| {
                    if (mod_decl.kind != .module_decl and mod_decl.kind != .import_decl) {
                        interp.registerDeclaration(mod_decl, module_env) catch {};
                    }
                }

                interp.registerModuleExports(module_key, mod_program.declarations, module_env) catch {};

                var path_segments = std.ArrayListUnmanaged([]const u8).empty;
                defer path_segments.deinit(allocator);
                var path_iter = std.mem.splitScalar(u8, entry.key_ptr.*, '.');
                while (path_iter.next()) |segment| {
                    path_segments.append(allocator, segment) catch continue;
                }
                if (path_segments.items.len > 0) {
                    interp.registerModuleNamespace(path_segments.items, mod_program.declarations, module_env) catch {};
                }

                // Backward compat: copy to global_env
                var binding_iter = module_env.bindings.iterator();
                while (binding_iter.next()) |b_entry| {
                    interp.global_env.define(b_entry.key_ptr.*, b_entry.value_ptr.value, b_entry.value_ptr.is_mutable) catch {};
                }
            }
        }
    }

    // Pass 2: Process module imports
    {
        var modules_iter = loader.loadedModulesIterator();
        while (modules_iter.next()) |entry| {
            if (entry.value_ptr.program) |mod_program| {
                const module_key = entry.key_ptr.*;
                if (bench_module_envs.get(module_key)) |module_env| {
                    for (mod_program.imports) |import_decl| {
                        interp.processImport(&import_decl, module_env) catch {};
                    }
                }
            }
        }
    }

    // Register non-bench declarations
    for (program.declarations) |*decl| {
        if (decl.kind != .bench_decl) {
            interp.registerDeclaration(decl, &interp.global_env) catch {};
        }
    }

    // Collect benchmarks
    var bench_count: u32 = 0;
    var fail_count: u32 = 0;

    if (!json_output) {
        try stdout.writeAll("\nRunning benchmarks...\n\n");
    } else {
        try stdout.writeAll("{\"benchmarks\":[");
    }

    var first_json = true;

    for (program.declarations) |*decl| {
        if (decl.kind == .bench_decl) {
            const bench_decl = decl.kind.bench_decl;
            bench_count += 1;

            // Determine iteration count: use requested, or auto-calibrate
            const iterations: u32 = if (requested_iterations > 0) requested_iterations else calibrateIterations(&interp, bench_decl.body);

            // Warmup: run 10% of iterations (at least 1)
            const warmup_count = @max(iterations / 10, 1);
            var bench_failed = false;
            for (0..warmup_count) |_| {
                for (bench_decl.body) |*stmt| {
                    _ = interp.evalStatement(stmt, &interp.global_env) catch |err| {
                        bench_failed = true;
                        var err_buf: [512]u8 = undefined;
                        const err_msg = std.fmt.bufPrint(&err_buf, "  FAIL: bench \"{s}\" - {}\n", .{ bench_decl.name, err }) catch "  FAIL\n";
                        stderr.writeAll(err_msg) catch {};
                        break;
                    };
                    if (bench_failed) break;
                }
                if (bench_failed) break;
            }

            if (bench_failed) {
                fail_count += 1;
                continue;
            }

            // Timed runs
            var total_ns: u64 = 0;
            var min_ns: u64 = std.math.maxInt(u64);
            var max_ns: u64 = 0;

            for (0..iterations) |_| {
                var timer = compat.Timer.start() catch {
                    bench_failed = true;
                    break;
                };

                for (bench_decl.body) |*stmt| {
                    _ = interp.evalStatement(stmt, &interp.global_env) catch |err| {
                        bench_failed = true;
                        var err_buf: [512]u8 = undefined;
                        const err_msg = std.fmt.bufPrint(&err_buf, "  FAIL: bench \"{s}\" - {}\n", .{ bench_decl.name, err }) catch "  FAIL\n";
                        stderr.writeAll(err_msg) catch {};
                        break;
                    };
                    if (bench_failed) break;
                }
                if (bench_failed) break;

                const elapsed = timer.read();
                total_ns += elapsed;
                if (elapsed < min_ns) min_ns = elapsed;
                if (elapsed > max_ns) max_ns = elapsed;
            }

            if (bench_failed) {
                fail_count += 1;
                continue;
            }

            const mean_ns = total_ns / iterations;

            if (json_output) {
                if (!first_json) {
                    try stdout.writeAll(",");
                }
                first_json = false;

                // Escape bench name for JSON (handle " and \)
                var escaped_name_buf: [512]u8 = undefined;
                const escaped_name = escapeJsonString(bench_decl.name, &escaped_name_buf);

                var json_buf: [2048]u8 = undefined;
                const json_entry = std.fmt.bufPrint(&json_buf, "{{\"name\":\"{s}\",\"iterations\":{d},\"total_ns\":{d},\"mean_ns\":{d},\"min_ns\":{d},\"max_ns\":{d}}}", .{
                    escaped_name, iterations, total_ns, mean_ns, min_ns, max_ns,
                }) catch {
                    stderr.writeAll("Warning: benchmark entry too large for JSON buffer, skipping\n") catch {};
                    continue;
                };
                try stdout.writeAll(json_entry);
            } else {
                var line_buf: [512]u8 = undefined;
                var mean_buf: [32]u8 = undefined;
                var min_buf2: [32]u8 = undefined;
                var max_buf2: [32]u8 = undefined;
                const mean_str = formatNanos(&mean_buf, mean_ns);
                const min_str = formatNanos(&min_buf2, min_ns);
                const max_str = formatNanos(&max_buf2, max_ns);
                const line = std.fmt.bufPrint(&line_buf, "  bench \"{s}\"\n    {d} iterations, mean {s}, min {s}, max {s}\n", .{
                    bench_decl.name,
                    iterations,
                    mean_str,
                    min_str,
                    max_str,
                }) catch continue;
                try stdout.writeAll(line);
            }
        }
    }

    if (json_output) {
        try stdout.writeAll("]}\n");
    } else {
        try stdout.writeAll("\n");
        var summary_buf: [256]u8 = undefined;
        if (fail_count > 0) {
            const summary = std.fmt.bufPrint(&summary_buf, "{d} benchmarks run, {d} failed.\n", .{ bench_count, fail_count }) catch "Benchmarks completed with failures.\n";
            try stderr.writeAll(summary);
            return error.BenchmarkFailed;
        } else if (bench_count == 0) {
            try stdout.writeAll("No benchmarks found.\n");
        } else {
            const summary = std.fmt.bufPrint(&summary_buf, "{d} benchmarks completed.\n", .{bench_count}) catch "Benchmarks completed.\n";
            try stdout.writeAll(summary);
        }
    }
}

/// Auto-calibrate iterations: run the body 3 times and use the median to scale to ~100ms total.
/// Multiple samples reduce the impact of OS scheduling jitter and interpreter startup overhead.
fn calibrateIterations(interp: *Kira.Interpreter, body: []const Kira.Statement) u32 {
    var samples: [3]u64 = undefined;
    for (&samples) |*sample| {
        var timer = compat.Timer.start() catch return 100;
        for (body) |*stmt| {
            _ = interp.evalStatement(stmt, &interp.global_env) catch return 100;
        }
        sample.* = timer.read();
    }

    // Sort and take median
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const median_ns = samples[1];
    if (median_ns == 0) return 10_000;

    // Target ~100ms of total runtime
    const target_ns: u64 = 100_000_000;
    const estimated: u64 = target_ns / median_ns;
    // Clamp between 1 and 1,000,000
    return @intCast(@min(@max(estimated, 1), 1_000_000));
}

fn formatNanos(buf: *[32]u8, ns: u64) []const u8 {
    if (ns < 1_000) {
        return std.fmt.bufPrint(buf, "{d} ns", .{ns}) catch "? ns";
    } else if (ns < 1_000_000) {
        return std.fmt.bufPrint(buf, "{d}.{d:0>2} us", .{
            ns / 1_000,
            (ns % 1_000) / 10,
        }) catch "? us";
    } else if (ns < 1_000_000_000) {
        return std.fmt.bufPrint(buf, "{d}.{d:0>2} ms", .{
            ns / 1_000_000,
            (ns % 1_000_000) / 10_000,
        }) catch "? ms";
    } else {
        return std.fmt.bufPrint(buf, "{d}.{d:0>2} s", .{
            ns / 1_000_000_000,
            (ns % 1_000_000_000) / 10_000_000,
        }) catch "? s";
    }
}

/// Escape a string for safe embedding in JSON. Handles special characters
/// including quotes, backslashes, control characters, and \r.
fn escapeJsonString(input: []const u8, buf: *[512]u8) []const u8 {
    var pos: usize = 0;
    for (input) |c| {
        switch (c) {
            '"' => {
                if (pos + 2 > buf.len) break;
                buf[pos] = '\\';
                buf[pos + 1] = '"';
                pos += 2;
            },
            '\\' => {
                if (pos + 2 > buf.len) break;
                buf[pos] = '\\';
                buf[pos + 1] = '\\';
                pos += 2;
            },
            '\n' => {
                if (pos + 2 > buf.len) break;
                buf[pos] = '\\';
                buf[pos + 1] = 'n';
                pos += 2;
            },
            '\r' => {
                if (pos + 2 > buf.len) break;
                buf[pos] = '\\';
                buf[pos + 1] = 'r';
                pos += 2;
            },
            '\t' => {
                if (pos + 2 > buf.len) break;
                buf[pos] = '\\';
                buf[pos + 1] = 't';
                pos += 2;
            },
            else => {
                if (c < 0x20) {
                    // Control characters: encode as \u00XX (6 bytes)
                    if (pos + 6 > buf.len) break;
                    const hex = "0123456789abcdef";
                    buf[pos] = '\\';
                    buf[pos + 1] = 'u';
                    buf[pos + 2] = '0';
                    buf[pos + 3] = '0';
                    buf[pos + 4] = hex[c >> 4];
                    buf[pos + 5] = hex[c & 0x0f];
                    pos += 6;
                } else {
                    if (pos + 1 > buf.len) break;
                    buf[pos] = c;
                    pos += 1;
                }
            },
        }
    }
    return buf[0..pos];
}

/// Start LSP server
fn runLsp(allocator: Allocator) !void {
    var stdin = compat.File.stdin();
    var stdout = compat.File.stdout();

    var server = Kira.lsp.Server.fromFiles(allocator, &stdin, &stdout);
    defer server.deinit();

    try server.run();
}

/// Interactive REPL
/// Format a Kira source file
fn fmtFile(allocator: Allocator, path: []const u8, check_only: bool) !void {
    const stdout = compat.File.stdout();
    const stderr = compat.File.stderr();

    const source = loadFileContent(allocator, stderr, path) orelse return error.FileNotFound;
    defer allocator.free(source);

    const formatted = Kira.formatter.format(allocator, source) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Error formatting '{s}': {}\n", .{ path, err }) catch "Format error\n";
        stderr.writeAll(msg) catch {};
        return error.FormatError;
    };
    defer allocator.free(formatted);

    if (check_only) {
        if (!std.mem.eql(u8, source, formatted)) {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Would reformat: {s}\n", .{path}) catch "Would reformat\n";
            stderr.writeAll(msg) catch {};
            return error.FormattingRequired;
        }
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Already formatted: {s}\n", .{path}) catch "Already formatted\n";
        stdout.writeAll(msg) catch {};
    } else {
        // Write formatted output back to file
        const file = compat.cwd().createFile(path, .{}) catch |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Error writing '{s}': {}\n", .{ path, err }) catch "Write error\n";
            stderr.writeAll(msg) catch {};
            return error.WriteError;
        };
        defer file.close();
        file.writeAll(formatted) catch return error.WriteError;

        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Formatted: {s}\n", .{path}) catch "Formatted\n";
        stdout.writeAll(msg) catch {};
    }
}

fn runRepl(allocator: Allocator) !void {
    const stdout = compat.File.stdout();
    const stdin = compat.File.stdin();

    try stdout.writeAll("Kira Programming Language v" ++ version ++ "\n");
    try stdout.writeAll("Type :help for help, :quit to exit\n\n");

    // Persistent state across REPL sessions
    var table = Kira.SymbolTable.init(allocator);
    defer table.deinit();

    // Arena for Value allocations (freed when REPL exits)
    var value_arena = std.heap.ArenaAllocator.init(allocator);
    defer value_arena.deinit();
    const arena_alloc = value_arena.allocator();

    var global_env = Kira.Environment.init(allocator);
    defer global_env.deinit();

    // Register builtins and stdlib using arena allocator
    try Kira.interpreter_mod.registerBuiltins(arena_alloc, &global_env);
    try Kira.interpreter_mod.registerStdlib(arena_alloc, &global_env);

    var show_tokens = false;
    var line_buf: [8192]u8 = undefined;
    var history = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        saveHistory(allocator, history.items);
        for (history.items) |h| {
            allocator.free(h);
        }
        history.deinit(allocator);
    }

    // Load persistent history
    loadHistory(allocator, &history);

    // Buffer for multiline input
    var multiline_buf = std.ArrayListUnmanaged(u8).empty;
    defer multiline_buf.deinit(allocator);

    while (true) {
        // Show continuation prompt if building multiline input
        if (multiline_buf.items.len > 0) {
            try stdout.writeAll("  ... ");
        } else {
            try stdout.writeAll("kira> ");
        }

        // Read line
        const line = readLine(stdin, &line_buf) catch |err| {
            if (err == error.EndOfStream) {
                try stdout.writeAll("\nGoodbye!\n");
                return;
            }
            return err;
        };

        if (line.len == 0 and multiline_buf.items.len == 0) continue;

        const trimmed = std.mem.trim(u8, line, " \t\r");

        // If building multiline input, append and check completeness
        if (multiline_buf.items.len > 0) {
            try multiline_buf.appendSlice(allocator, "\n");
            try multiline_buf.appendSlice(allocator, trimmed);

            if (!isIncomplete(multiline_buf.items)) {
                // Complete — process the accumulated input
                const full_input = try allocator.dupe(u8, multiline_buf.items);
                defer allocator.free(full_input);
                multiline_buf.clearRetainingCapacity();

                const history_entry = try allocator.dupe(u8, full_input);
                try history.append(allocator, history_entry);

                try processInput(allocator, full_input, show_tokens, &table, &global_env, stdout);
            }
            continue;
        }

        if (trimmed.len == 0) continue;

        // Tab completion: if input contains a tab character, show completions
        if (std.mem.indexOfScalar(u8, trimmed, '\t') != null) {
            const prefix = std.mem.trimEnd(u8, trimmed, "\t ");
            try showCompletions(allocator, prefix, &table, stdout);
            continue;
        }

        // Add to history
        const history_entry = try allocator.dupe(u8, trimmed);
        try history.append(allocator, history_entry);

        // Handle REPL commands
        if (std.mem.startsWith(u8, trimmed, ":")) {
            if (std.mem.eql(u8, trimmed, ":quit") or std.mem.eql(u8, trimmed, ":q")) {
                try stdout.writeAll("Goodbye!\n");
                return;
            } else if (std.mem.eql(u8, trimmed, ":help") or std.mem.eql(u8, trimmed, ":h")) {
                try printReplHelp(stdout);
            } else if (std.mem.eql(u8, trimmed, ":tokens")) {
                show_tokens = !show_tokens;
                if (show_tokens) {
                    try stdout.writeAll("Token display enabled\n");
                } else {
                    try stdout.writeAll("Token display disabled\n");
                }
            } else if (std.mem.eql(u8, trimmed, ":clear")) {
                // Reset environment and arena - use _ to explicitly discard the result
                global_env.deinit();
                _ = value_arena.reset(.retain_capacity);
                global_env = Kira.Environment.init(allocator);
                try Kira.interpreter_mod.registerBuiltins(arena_alloc, &global_env);
                try Kira.interpreter_mod.registerStdlib(arena_alloc, &global_env);
                try stdout.writeAll("Environment cleared\n");
            } else if (std.mem.startsWith(u8, trimmed, ":type ")) {
                const expr_text = trimmed[6..];
                try evalType(allocator, expr_text, stdout, &table);
            } else if (std.mem.startsWith(u8, trimmed, ":load ")) {
                const file_path = std.mem.trim(u8, trimmed[6..], " \t");
                loadFile(allocator, file_path, &table, &global_env, stdout) catch |err| {
                    var buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "Error loading file: {}\n", .{err}) catch "Error loading file\n";
                    try stdout.writeAll(msg);
                };
            } else {
                try stdout.writeAll("Unknown command. Type :help for available commands.\n");
            }
            continue;
        }

        // Check if input is incomplete (unmatched braces)
        if (isIncomplete(trimmed)) {
            try multiline_buf.appendSlice(allocator, trimmed);
            continue;
        }

        try processInput(allocator, trimmed, show_tokens, &table, &global_env, stdout);
    }
}

/// Check if input has unmatched braces/parens/brackets
fn isIncomplete(input: []const u8) bool {
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var in_string = false;
    var prev_char: u8 = 0;

    for (input) |c| {
        if (in_string) {
            if (c == '"' and prev_char != '\\') {
                in_string = false;
            }
            prev_char = c;
            continue;
        }

        switch (c) {
            '"' => in_string = true,
            '{' => brace_depth += 1,
            '}' => brace_depth -= 1,
            '(' => paren_depth += 1,
            ')' => paren_depth -= 1,
            '[' => bracket_depth += 1,
            ']' => bracket_depth -= 1,
            else => {},
        }
        prev_char = c;
    }

    return brace_depth > 0 or paren_depth > 0 or bracket_depth > 0;
}

/// Process a complete REPL input (single or multiline)
fn processInput(
    allocator: Allocator,
    input: []const u8,
    show_tokens: bool,
    table: *Kira.SymbolTable,
    env: *Kira.Environment,
    writer: anytype,
) !void {
    // Show tokens if enabled
    if (show_tokens) {
        var tokens = Kira.tokenize(allocator, input) catch |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Lexer error: {}\n", .{err}) catch "Lexer error\n";
            try writer.writeAll(msg);
            return;
        };
        defer tokens.deinit(allocator);

        try writer.writeAll("Tokens:\n");
        var print_buf: [512]u8 = undefined;
        for (tokens.items) |tok| {
            const tok_line = std.fmt.bufPrint(&print_buf, "  {s}: \"{s}\" at {d}:{d}\n", .{
                @tagName(tok.type),
                tok.lexeme,
                tok.span.start.line,
                tok.span.start.column,
            }) catch continue;
            try writer.writeAll(tok_line);
        }
    }

    // Evaluate the input
    evalLine(allocator, input, table, env, writer) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Error: {}\n", .{err}) catch "Error\n";
        try writer.writeAll(msg);
    };
}

/// Show tab completions for a prefix
fn showCompletions(
    allocator: Allocator,
    input: []const u8,
    table: *Kira.SymbolTable,
    writer: anytype,
) !void {
    // Extract the last word as the prefix to complete
    const prefix = blk: {
        var i = input.len;
        while (i > 0) {
            i -= 1;
            const c = input[i];
            if (c == ' ' or c == '(' or c == ',' or c == '.' or c == '{' or c == '[') {
                break :blk input[i + 1 ..];
            }
        }
        break :blk input;
    };

    if (prefix.len == 0) return;

    // Use the LSP features module for completions
    const items = Kira.lsp.features.getCompletions(allocator, table, prefix) catch return;
    defer allocator.free(items);

    if (items.len == 0) {
        try writer.writeAll("No completions found.\n");
        return;
    }

    for (items) |item| {
        try writer.writeAll("  ");
        try writer.writeAll(item.label);
        try writer.writeAll("\n");
    }
}

/// History file path
fn getHistoryPath(allocator: Allocator, buf: *[4096]u8) ?[]const u8 {
    const home = compat.getEnvVarOwned(allocator, "HOME") catch return null;
    defer allocator.free(home);
    const path = std.fmt.bufPrint(buf, "{s}/.kira_history", .{home}) catch return null;
    return path;
}

/// Load history from ~/.kira_history
fn loadHistory(allocator: Allocator, history: *std.ArrayListUnmanaged([]const u8)) void {
    var path_buf: [4096]u8 = undefined;
    const path = getHistoryPath(allocator, &path_buf) orelse return;

    const file = compat.cwd().openFile(path, .{}) catch return;
    defer file.close();

    const content = file.readToEndAlloc(allocator, 1024 * 1024) catch return;
    defer allocator.free(content);

    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const entry = allocator.dupe(u8, line) catch continue;
        history.append(allocator, entry) catch {
            allocator.free(entry);
            continue;
        };
    }
}

/// Save history to ~/.kira_history
fn saveHistory(allocator: Allocator, history: []const []const u8) void {
    var path_buf: [4096]u8 = undefined;
    const path = getHistoryPath(allocator, &path_buf) orelse return;

    const file = compat.cwd().createFile(path, .{}) catch return;
    defer file.close();

    // Save last 1000 entries
    const start = if (history.len > 1000) history.len - 1000 else 0;
    for (history[start..]) |entry| {
        file.writeAll(entry) catch return;
        file.writeAll("\n") catch return;
    }
}

fn readLine(stdin: compat.File, buf: []u8) ![]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = try stdin.read(&byte);
        if (n == 0) {
            if (len == 0) return error.EndOfStream;
            break;
        }
        if (byte[0] == '\n') break;
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

fn printReplHelp(writer: anytype) !void {
    try writer.writeAll(
        \\REPL Commands:
        \\  :help, :h         Show this help message
        \\  :quit, :q         Exit the REPL
        \\  :type <expr>      Show the type of an expression
        \\  :load <file>      Load a .ki file into the environment
        \\  :clear            Clear the REPL environment
        \\  :tokens           Toggle token display mode
        \\
        \\Features:
        \\  - Multiline input: unmatched braces continue on next line
        \\  - Tab completion: type a prefix and press Tab
        \\  - History: persisted to ~/.kira_history
        \\
        \\Examples:
        \\  let x: i32 = 42
        \\  x + 1
        \\  fn add(a: i32, b: i32) -> i32 { a + b }
        \\  std.io.println("Hello!")
        \\
    );
}

/// Evaluate a line in the REPL
fn evalLine(
    allocator: Allocator,
    input: []const u8,
    table: *Kira.SymbolTable,
    env: *Kira.Environment,
    writer: anytype,
) !void {
    // Wrap input to make it a valid program
    // Try as expression first, then as statement/declaration
    const wrapped = try wrapInput(allocator, input);
    defer allocator.free(wrapped);

    // Parse
    var program = Kira.parse(allocator, wrapped) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Parse error: {}\n", .{err}) catch "Parse error\n";
        try writer.writeAll(msg);
        return;
    };
    defer program.deinit();

    // Resolve
    Kira.resolve(allocator, &program, table) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Resolution error: {}\n", .{err}) catch "Resolution error\n";
        try writer.writeAll(msg);
        return;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s}: {s} at {d}:{d}\n", .{
                diag.kind.toString(),
                diag.message,
                diag.span.start.line,
                diag.span.start.column,
            }) catch "Type error\n";
            try writer.writeAll(msg);
        }
        return;
    };

    // Interpret
    var interp = Kira.Interpreter.init(allocator, table);
    defer interp.deinit();

    // Copy existing bindings to interpreter's global env
    // Use arena allocator so Value allocations are freed with the interpreter
    const interp_arena = interp.arenaAlloc();
    try Kira.interpreter_mod.registerBuiltins(interp_arena, &interp.global_env);
    try Kira.interpreter_mod.registerStdlib(interp_arena, &interp.global_env);
    interp.registerBuiltinMethods();

    // Copy user-defined bindings
    var binding_iter = env.bindings.iterator();
    while (binding_iter.next()) |entry| {
        interp.global_env.define(entry.key_ptr.*, entry.value_ptr.value, entry.value_ptr.is_mutable) catch {};
    }

    const result = interp.interpret(&program) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Runtime error: {}\n", .{err}) catch "Runtime error\n";
        try writer.writeAll(msg);
        // Print error context if available
        if (interp.getErrorContext()) |context| {
            var ctx_buf: [512]u8 = undefined;
            const ctx_msg = std.fmt.bufPrint(&ctx_buf, "  {s}\n", .{context}) catch "";
            try writer.writeAll(ctx_msg);
        }
        return;
    };

    // Copy new bindings back to persistent environment
    var new_iter = interp.global_env.bindings.iterator();
    while (new_iter.next()) |entry| {
        env.define(entry.key_ptr.*, entry.value_ptr.value, entry.value_ptr.is_mutable) catch {};
    }

    // Print result
    if (result) |val| {
        if (val != .void) {
            var buf: [1024]u8 = undefined;
            const output = formatValue(val, &buf);
            try writer.writeAll(output);
            try writer.writeAll("\n");
        }
    }
}

/// Wrap REPL input to make it a valid program
fn wrapInput(allocator: Allocator, input: []const u8) ![]const u8 {
    // Check if it looks like a declaration (fn, let, type, etc.)
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "fn ") or
        std.mem.startsWith(u8, trimmed, "let ") or
        std.mem.startsWith(u8, trimmed, "const ") or
        std.mem.startsWith(u8, trimmed, "type ") or
        std.mem.startsWith(u8, trimmed, "effect ") or
        std.mem.startsWith(u8, trimmed, "pub ") or
        std.mem.startsWith(u8, trimmed, "import ") or
        std.mem.startsWith(u8, trimmed, "module "))
    {
        // It's a declaration, return as-is
        return try allocator.dupe(u8, input);
    }

    // Wrap expression in effect main to handle IO
    var result = std.ArrayListUnmanaged(u8).empty;
    errdefer result.deinit(allocator);

    try result.appendSlice(allocator, "effect fn main() -> void { std.io.println(std.string.to_string(");
    try result.appendSlice(allocator, input);
    try result.appendSlice(allocator, ")) }");

    return try result.toOwnedSlice(allocator);
}

/// Show the type of an expression
fn evalType(
    allocator: Allocator,
    input: []const u8,
    writer: anytype,
    table: *Kira.SymbolTable,
) !void {
    // Create a temporary declaration to type-check the expression
    var buf_storage: [8192]u8 = undefined;
    const wrapped = std.fmt.bufPrint(&buf_storage, "fn _type_check_() -> void {{ let _: auto = {s} }}", .{input}) catch {
        try writer.writeAll("Expression too long\n");
        return;
    };

    // Parse
    var program = Kira.parse(allocator, wrapped) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Parse error: {}\n", .{err}) catch "Parse error\n";
        try writer.writeAll(msg);
        return;
    };
    defer program.deinit();

    // Resolve
    Kira.resolve(allocator, &program, table) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Resolution error: {}\n", .{err}) catch "Resolution error\n";
        try writer.writeAll(msg);
        return;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s}\n", .{diag.message}) catch "Type error\n";
            try writer.writeAll(msg);
        }
        return;
    };

    // Extract the expression's type from the AST
    // The program is: fn _type_check_() -> void { let _: auto = <EXPR> }
    // We find the let binding's initializer and type-check it again
    const expr = findExprInProgram(program) orelse {
        try writer.writeAll("Expression is well-typed\n");
        return;
    };

    // Create a fresh checker to evaluate the expression type
    var expr_checker = Kira.TypeChecker.init(allocator, table);
    defer expr_checker.deinit();

    // Enter the function scope so symbol lookup works
    _ = try table.enterScope(.function);
    defer table.leaveScope() catch {};

    const resolved_type = expr_checker.checkExpression(expr) catch {
        try writer.writeAll("Expression is well-typed\n");
        return;
    };

    const type_str = resolved_type.toString(allocator) catch {
        try writer.writeAll("Expression is well-typed\n");
        return;
    };
    defer allocator.free(type_str);

    try writer.writeAll(type_str);
    try writer.writeAll("\n");
}

/// Find the expression inside the type-check wrapper:
/// fn _type_check_() -> void { let _: auto = <EXPR> }
fn findExprInProgram(program: Kira.Program) ?*const Kira.Expression {
    if (program.declarations.len == 0) return null;
    const decl = &program.declarations[0];
    switch (decl.kind) {
        .function_decl => |fd| {
            const body = fd.body orelse return null;
            if (body.len == 0) return null;
            switch (body[0].kind) {
                .let_binding => |lb| return lb.initializer,
                else => return null,
            }
        },
        else => return null,
    }
}

/// Load a file into the REPL environment
fn loadFile(
    allocator: Allocator,
    path: []const u8,
    table: *Kira.SymbolTable,
    env: *Kira.Environment,
    writer: anytype,
) !void {
    const file = compat.cwd().openFile(path, .{}) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Cannot open file '{s}': {}\n", .{ path, err }) catch "Cannot open file\n";
        try writer.writeAll(msg);
        return error.FileNotFound;
    };
    defer file.close();

    const source = try file.readToEndAlloc(allocator, 10 * 1024 * 1024);
    defer allocator.free(source);

    // Parse
    var program = Kira.parse(allocator, source) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Parse error: {}\n", .{err}) catch "Parse error\n";
        try writer.writeAll(msg);
        return error.ParseError;
    };
    defer program.deinit();

    // Resolve
    Kira.resolve(allocator, &program, table) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Resolution error: {}\n", .{err}) catch "Resolution error\n";
        try writer.writeAll(msg);
        return error.ResolveError;
    };

    // Type check
    var checker = Kira.TypeChecker.init(allocator, table);
    defer checker.deinit();

    checker.check(&program) catch {
        for (checker.getDiagnostics()) |diag| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s}: {s}\n", .{ diag.kind.toString(), diag.message }) catch "Type error\n";
            try writer.writeAll(msg);
        }
        return error.TypeCheckError;
    };

    // Register declarations in environment
    var interp = Kira.Interpreter.init(allocator, table);
    defer interp.deinit();

    // Use arena allocator so Value allocations are freed with the interpreter
    const interp_arena = interp.arenaAlloc();
    try Kira.interpreter_mod.registerBuiltins(interp_arena, &interp.global_env);
    try Kira.interpreter_mod.registerStdlib(interp_arena, &interp.global_env);
    interp.registerBuiltinMethods();

    _ = interp.interpret(&program) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Runtime error: {}\n", .{err}) catch "Runtime error\n";
        try writer.writeAll(msg);
        // Print error context if available
        if (interp.getErrorContext()) |context| {
            var ctx_buf: [512]u8 = undefined;
            const ctx_msg = std.fmt.bufPrint(&ctx_buf, "  {s}\n", .{context}) catch "";
            try writer.writeAll(ctx_msg);
        }
        return error.RuntimeError;
    };

    // Copy bindings to persistent environment
    var iter = interp.global_env.bindings.iterator();
    while (iter.next()) |entry| {
        env.define(entry.key_ptr.*, entry.value_ptr.value, entry.value_ptr.is_mutable) catch {};
    }

    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Loaded: {s}\n", .{path}) catch "File loaded\n";
    try writer.writeAll(msg);
}

/// Maximum depth for value formatting to prevent stack overflow on deeply nested structures.
/// Conservative limit (50) to avoid excessive stack usage (~200KB worst case).
const max_format_depth: usize = 50;

/// Stream a runtime value to a writer (avoids buffer overflow on large/deep structures)
fn formatValueWriter(val: Kira.Value, writer: anytype, depth: usize) !void {
    if (depth >= max_format_depth) {
        try writer.writeAll("...");
        return;
    }

    switch (val) {
        .integer => |i| try writer.print("{d}", .{i}),
        .float => |f| try writer.print("{d}", .{f}),
        .string => |s| try writer.print("\"{s}\"", .{s}),
        .char => |c| try writer.print("'{u}'", .{c}),
        .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
        .void => try writer.writeAll("()"),
        .none => try writer.writeAll("None"),
        .nil => try writer.writeAll("[]"),
        .some => |inner| {
            try writer.writeAll("Some(");
            try formatValueWriter(inner.*, writer, depth + 1);
            try writer.writeAll(")");
        },
        .ok => |inner| {
            try writer.writeAll("Ok(");
            try formatValueWriter(inner.*, writer, depth + 1);
            try writer.writeAll(")");
        },
        .err => |inner| {
            try writer.writeAll("Err(");
            try formatValueWriter(inner.*, writer, depth + 1);
            try writer.writeAll(")");
        },
        .tuple => |items| {
            if (items.len == 0) {
                try writer.writeAll("()");
            } else {
                try writer.writeAll("(");
                for (items, 0..) |item, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try formatValueWriter(item, writer, depth + 1);
                }
                try writer.writeAll(")");
            }
        },
        .array => |items| {
            if (items.len == 0) {
                try writer.writeAll("[]");
            } else {
                try writer.print("[{d} items]", .{items.len});
            }
        },
        .record => try writer.writeAll("<record>"),
        .function => |f| try writer.print("<fn {s}>", .{f.name orelse "anonymous"}),
        .variant => |v| {
            if (v.fields) |fields| {
                switch (fields) {
                    .tuple => |tuple_vals| {
                        if (tuple_vals.len == 1) {
                            try writer.print("{s}(", .{v.name});
                            try formatValueWriter(tuple_vals[0], writer, depth + 1);
                            try writer.writeAll(")");
                        } else {
                            try writer.print("{s}(...)", .{v.name});
                        }
                    },
                    .record => try writer.print("{s}{{...}}", .{v.name}),
                }
            } else {
                try writer.writeAll(v.name);
            }
        },
        .cons => try writer.writeAll("<list>"),
        .io => |inner| {
            try writer.writeAll("IO(");
            try formatValueWriter(inner.*, writer, depth + 1);
            try writer.writeAll(")");
        },
        .reference => |ref| {
            try writer.writeAll("ref ");
            try formatValueWriter(ref.*, writer, depth + 1);
        },
    }
}

/// Simple fixed-buffer writer replacement for removed std.io.fixedBufferStream.
const FixedBufferWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub const Error = error{NoSpaceLeft};

    pub fn writeAll(self: *FixedBufferWriter, bytes: []const u8) Error!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *FixedBufferWriter, byte: u8) Error!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = byte;
        self.pos += 1;
    }

    pub fn print(self: *FixedBufferWriter, comptime fmt: []const u8, args: anytype) Error!void {
        const remaining = self.buf[self.pos..];
        const s = std.fmt.bufPrint(remaining, fmt, args) catch return error.NoSpaceLeft;
        self.pos += s.len;
    }

    pub fn getWritten(self: *const FixedBufferWriter) []const u8 {
        return self.buf[0..self.pos];
    }
};

/// Format a runtime value to a buffer (wrapper for backward compatibility)
fn formatValue(val: Kira.Value, buf: []u8) []const u8 {
    var stream = FixedBufferWriter{ .buf = buf };
    formatValueWriter(val, &stream, 0) catch {
        return "<value>";
    };
    return stream.getWritten();
}

/// Format a parse error with source context
fn formatParseError(writer: anytype, path: []const u8, source: []const u8, err: anyerror) !void {
    _ = source;
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "error[parse]: {s}: {}\n", .{ path, err }) catch "Parse error\n";
    try writer.writeAll(msg);
}

/// Format a resolve error with source context
fn formatResolveError(writer: anytype, path: []const u8, source: []const u8, err: anyerror) !void {
    _ = source;
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "error[resolve]: {s}: {}\n", .{ path, err }) catch "Resolve error\n";
    try writer.writeAll(msg);
}

/// Format a module load error with searched paths and hints
fn formatModuleError(writer: anytype, err_info: Kira.ModuleLoader.LoadErrorInfo, source: []const u8, file_path: []const u8) !void {
    var buf: [1024]u8 = undefined;

    // Header line
    const header = std.fmt.bufPrint(&buf, "error[module]: Module '{s}' not found\n", .{err_info.module_path}) catch "error[module]: Module not found\n";
    try writer.writeAll(header);

    // Location (if span is available)
    if (err_info.span) |span| {
        const loc = std.fmt.bufPrint(&buf, "  --> {s}:{d}:{d}\n", .{
            file_path,
            span.start.line,
            span.start.column,
        }) catch "";
        try writer.writeAll(loc);

        // Source line (if available)
        if (Kira.diagnostic.getSourceLine(source, span.start.line)) |line| {
            const gutter = std.fmt.bufPrint(&buf, "   {d} | ", .{span.start.line}) catch "     | ";
            try writer.writeAll(gutter);
            try writer.writeAll(line);
            try writer.writeAll("\n");

            // Pointer line
            try writer.writeAll("     | ");
            var i: usize = 1;
            while (i < span.start.column) : (i += 1) {
                try writer.writeAll(" ");
            }
            // Underline the module name
            var j: usize = 0;
            while (j < err_info.module_path.len) : (j += 1) {
                try writer.writeAll("^");
            }
            try writer.writeAll("\n");
        }
    } else {
        // Just show the file path
        const loc = std.fmt.bufPrint(&buf, "  --> {s}\n", .{file_path}) catch "";
        try writer.writeAll(loc);
    }

    // Show searched paths
    if (err_info.searched_paths) |paths| {
        if (paths.len > 0) {
            try writer.writeAll("\nSearched in:\n");
            for (paths) |p| {
                const path_line = std.fmt.bufPrint(&buf, "  - {s}\n", .{p}) catch "";
                try writer.writeAll(path_line);
            }
        }
    }

    // Hint about kira.toml
    try writer.writeAll("\nhint: Add module path to kira.toml:\n");
    try writer.writeAll("  [modules]\n");

    // Extract the root module name for the hint
    const root_name = blk: {
        if (std.mem.indexOfScalar(u8, err_info.module_path, '.')) |dot_pos| {
            break :blk err_info.module_path[0..dot_pos];
        }
        break :blk err_info.module_path;
    };

    const hint = std.fmt.bufPrint(&buf, "  {s} = \"path/to/module.ki\"\n\n", .{root_name}) catch "  module = \"path/to/module.ki\"\n\n";
    try writer.writeAll(hint);
}

/// Load file content, reporting errors to stderr. Returns null on failure.
fn loadFileContent(allocator: Allocator, stderr: compat.File, path: []const u8) ?[]const u8 {
    const file = compat.cwd().openFile(path, .{}) catch {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Error: Cannot open file '{s}'\n", .{path}) catch "Error opening file\n";
        stderr.writeAll(msg) catch {};
        return null;
    };
    defer file.close();

    return file.readToEndAlloc(allocator, 10 * 1024 * 1024) catch {
        stderr.writeAll("Error reading file\n") catch {};
        return null;
    };
}

/// Render a parse error using the diagnostic renderer
fn renderParseError(writer: anytype, renderer: Kira.diagnostic.DiagnosticRenderer, err: Kira.ParseErrorInfo) !void {
    // Build message with expected/found info
    var msg_buf: [1024]u8 = undefined;
    const message = if (err.expected) |expected|
        std.fmt.bufPrint(&msg_buf, "{s} (expected {s}, found {s})", .{
            err.message,
            expected,
            err.found orelse "unknown",
        }) catch err.message
    else
        err.message;

    try renderer.render(writer, .{
        .message = message,
        .span = .{
            .start = .{ .line = err.line, .column = err.column, .offset = 0 },
            .end = .{ .line = err.line, .column = err.column + 1, .offset = 0 },
        },
        .severity = .err,
    });
}

/// Render a type checker diagnostic using the diagnostic renderer
fn renderTypeCheckDiagnostic(writer: anytype, renderer: Kira.diagnostic.DiagnosticRenderer, diag: Kira.TypeCheckDiagnostic) !void {
    const severity: Kira.diagnostic.Severity = switch (diag.kind) {
        .err => .err,
        .warning => .warning,
        .hint => .hint,
    };

    // Convert related info
    var related_buf: [16]Kira.diagnostic.RelatedInfo = undefined;
    var related: ?[]const Kira.diagnostic.RelatedInfo = null;
    if (diag.related) |diag_related| {
        const count = @min(diag_related.len, related_buf.len);
        for (diag_related[0..count], 0..) |info, i| {
            related_buf[i] = .{ .message = info.message, .span = info.span };
        }
        related = related_buf[0..count];
    }

    try renderer.render(writer, .{
        .message = diag.message,
        .span = diag.span,
        .severity = severity,
        .related = related,
    });
}

/// Render a resolver diagnostic using the diagnostic renderer
fn renderResolverDiagnostic(writer: anytype, renderer: Kira.diagnostic.DiagnosticRenderer, diag: Kira.ResolverDiagnostic) !void {
    const severity: Kira.diagnostic.Severity = switch (diag.kind) {
        .err => .err,
        .warning => .warning,
        .hint => .hint,
    };

    var related_buf: [16]Kira.diagnostic.RelatedInfo = undefined;
    var related: ?[]const Kira.diagnostic.RelatedInfo = null;
    if (diag.related) |diag_related| {
        const count = @min(diag_related.len, related_buf.len);
        for (diag_related[0..count], 0..) |info, i| {
            related_buf[i] = .{ .message = info.message, .span = info.span };
        }
        related = related_buf[0..count];
    }

    try renderer.render(writer, .{
        .message = diag.message,
        .span = diag.span,
        .severity = severity,
        .related = related,
    });
}

test "Kira tokenize works" {
    var tokens = try Kira.tokenize(std.testing.allocator, "let x: i32 = 1");
    defer tokens.deinit(std.testing.allocator);
    try std.testing.expect(tokens.items.len > 0);
}

test "parse args help" {
    // This is just a smoke test since we can't easily mock args
    const empty_args: [][:0]u8 = @constCast(&[_][:0]u8{});
    _ = parseArgs(empty_args) catch Args{
        .mode = .repl,
        .file_path = null,
        .show_tokens = false,
        .show_ast = false,
        .no_color = false,
        .fmt_check = false,
        .output_path = null,
        .init_name = null,
        .user_args = &.{},
        .bench_json = false,
        .bench_iterations = 0,
        .coverage = false,
        .coverage_json = false,
        .lib_mode = false,
        .emit_header = false,
        .emit_manifest = false,
    };
}

test "format value" {
    var buf: [256]u8 = undefined;

    const int_val = Kira.Value{ .integer = 42 };
    const int_str = formatValue(int_val, &buf);
    try std.testing.expectEqualStrings("42", int_str);

    const bool_val = Kira.Value{ .boolean = true };
    const bool_str = formatValue(bool_val, &buf);
    try std.testing.expectEqualStrings("true", bool_str);

    const void_val = Kira.Value{ .void = {} };
    const void_str = formatValue(void_val, &buf);
    try std.testing.expectEqualStrings("()", void_str);
}

test "get source line" {
    const source = "line one\nline two\nline three";

    const line1 = Kira.diagnostic.getSourceLine(source, 1);
    try std.testing.expect(line1 != null);
    try std.testing.expectEqualStrings("line one", line1.?);

    const line2 = Kira.diagnostic.getSourceLine(source, 2);
    try std.testing.expect(line2 != null);
    try std.testing.expectEqualStrings("line two", line2.?);

    const line3 = Kira.diagnostic.getSourceLine(source, 3);
    try std.testing.expect(line3 != null);
    try std.testing.expectEqualStrings("line three", line3.?);

    const line4 = Kira.diagnostic.getSourceLine(source, 4);
    try std.testing.expect(line4 == null);
}

test "runFile supports cross-file aliased imports end-to-end" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cdir = compat.Dir{ .handle = tmp.dir.handle };

    try tmp_cdir.writeFile(.{
        .sub_path = "a.ki",
        .data =
        \\module a
        \\
        \\pub type Thing = { x: u64 }
        \\
        \\pub fn mk(x: u64) -> Thing {
        \\    return Thing { x: x }
        \\}
        \\
        \\pub fn get(t: Thing) -> u64 {
        \\    return t.x
        \\}
        ,
    });

    try tmp_cdir.writeFile(.{
        .sub_path = "main.ki",
        .data =
        \\module main
        \\import a.{ Thing as T, mk as make, get }
        \\
        \\effect fn main() -> void {
        \\    let t: T = make(7u64)
        \\    let x: u64 = get(t)
        \\    if x == 0u64 {
        \\        std.io.println("unreachable")
        \\    }
        \\}
        ,
    });

    const main_path = try tmp_cdir.realpathAlloc(allocator, "main.ki");
    defer allocator.free(main_path);

    try runFile(allocator, main_path, true, &[_][]const u8{}, false);
}

test "buildFile --lib produces .c, .h, and .kl files" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cdir = compat.Dir{ .handle = tmp.dir.handle };

    try tmp_cdir.writeFile(.{
        .sub_path = "mylib.ki",
        .data =
        \\module mylib
        \\
        \\pub fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        ,
    });

    const lib_path = try tmp_cdir.realpathAlloc(allocator, "mylib.ki");
    defer allocator.free(lib_path);

    // Use /dev/null for stdout to avoid interfering with zig build test's --listen=- protocol
    const dev_null = try compat.cwd().openFile("/dev/null", .{ .mode = .write_only });
    defer dev_null.close();
    try buildFileWithIO(allocator, lib_path, null, false, true, false, false, dev_null, compat.File.stderr());

    // Verify .c file exists
    const c_file = try tmp_cdir.openFile("mylib.c", .{});
    c_file.close();

    // Verify .h file exists and has correct content
    const h_file = try tmp_cdir.openFile("mylib.h", .{});
    defer h_file.close();
    const h_content = try h_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(h_content);

    try std.testing.expect(std.mem.indexOf(u8, h_content, "#ifndef KIRA_MYLIB_H") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_content, "int32_t add(int32_t a, int32_t b)") != null);

    // Verify .kl file exists and has correct content
    const kl_file = try tmp_cdir.openFile("mylib.kl", .{});
    defer kl_file.close();
    const kl_content = try kl_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(kl_content);

    try std.testing.expect(std.mem.indexOf(u8, kl_content, "extern {") != null);
    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn add(a: i32, b: i32) -> i32") != null);

    // Verify .json manifest exists and has correct content
    const json_file = try tmp_cdir.openFile("mylib.json", .{});
    defer json_file.close();
    const json_content = try json_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(json_content);

    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"module\": \"mylib\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"add\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"i32\"") != null);
}

test "buildFile --emit-header produces only .h and .kl (no .c)" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cdir = compat.Dir{ .handle = tmp.dir.handle };

    try tmp_cdir.writeFile(.{
        .sub_path = "hdrlib.ki",
        .data =
        \\module hdrlib
        \\
        \\pub fn scale(x: f64) -> f64 {
        \\    return x
        \\}
        ,
    });

    const lib_path = try tmp_cdir.realpathAlloc(allocator, "hdrlib.ki");
    defer allocator.free(lib_path);

    // Use /dev/null for stdout to avoid interfering with zig build test's --listen=- protocol
    const dev_null = try compat.cwd().openFile("/dev/null", .{ .mode = .write_only });
    defer dev_null.close();
    try buildFileWithIO(allocator, lib_path, null, false, false, true, false, dev_null, compat.File.stderr());

    // .h should exist
    const h_file = try tmp_cdir.openFile("hdrlib.h", .{});
    defer h_file.close();
    const h_content = try h_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(h_content);

    try std.testing.expect(std.mem.indexOf(u8, h_content, "double scale(double x)") != null);

    // .kl should exist
    const kl_file = try tmp_cdir.openFile("hdrlib.kl", .{});
    defer kl_file.close();
    const kl_content = try kl_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(kl_content);

    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn scale(x: f64) -> f64") != null);

    // .c should NOT exist (emit-header skips codegen)
    const c_result = tmp_cdir.openFile("hdrlib.c", .{});
    if (c_result) |f| {
        f.close();
        return error.UnexpectedFile; // .c should not exist
    } else |_| {
        // Expected: file not found
    }
}

test "buildFile --manifest produces only .json (no .c/.h/.kl)" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cdir = compat.Dir{ .handle = tmp.dir.handle };

    try tmp_cdir.writeFile(.{
        .sub_path = "mlib.ki",
        .data =
        \\module mlib
        \\
        \\pub fn scale(x: f64) -> f64 {
        \\    return x
        \\}
        \\
        \\pub fn greet(name: string) -> string {
        \\    return name
        \\}
        ,
    });

    const lib_path = try tmp_cdir.realpathAlloc(allocator, "mlib.ki");
    defer allocator.free(lib_path);

    const dev_null = try compat.cwd().openFile("/dev/null", .{ .mode = .write_only });
    defer dev_null.close();
    try buildFileWithIO(allocator, lib_path, null, false, false, false, true, dev_null, compat.File.stderr());

    // .json should exist and have correct content
    const json_file = try tmp_cdir.openFile("mlib.json", .{});
    defer json_file.close();
    const json_content = try json_file.readToEndAlloc(allocator, 8192);
    defer allocator.free(json_content);

    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"module\": \"mlib\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"scale\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"f64\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"greet\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"string\"") != null);

    // .c, .h, .kl should NOT exist
    if (tmp_cdir.openFile("mlib.c", .{})) |f| {
        f.close();
        return error.UnexpectedFile;
    } else |_| {}
    if (tmp_cdir.openFile("mlib.h", .{})) |f| {
        f.close();
        return error.UnexpectedFile;
    } else |_| {}
    if (tmp_cdir.openFile("mlib.kl", .{})) |f| {
        f.close();
        return error.UnexpectedFile;
    } else |_| {}
}

test "buildFile --lib end-to-end with mixed types" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cdir = compat.Dir{ .handle = tmp.dir.handle };

    try tmp_cdir.writeFile(.{
        .sub_path = "mixlib.ki",
        .data =
        \\module mixlib
        \\
        \\pub fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\
        \\pub fn scale(x: f64) -> f64 {
        \\    return x
        \\}
        \\
        \\pub fn greet(name: string) -> string {
        \\    return name
        \\}
        \\
        \\pub fn check(flag: bool) -> bool {
        \\    return flag
        \\}
        ,
    });

    const lib_path = try tmp_cdir.realpathAlloc(allocator, "mixlib.ki");
    defer allocator.free(lib_path);

    const dev_null = try compat.cwd().openFile("/dev/null", .{ .mode = .write_only });
    defer dev_null.close();
    try buildFileWithIO(allocator, lib_path, null, false, true, false, false, dev_null, compat.File.stderr());

    // Verify all four output files exist
    const c_file = try tmp_cdir.openFile("mixlib.c", .{});
    c_file.close();

    // .h: verify typed declarations
    const h_file = try tmp_cdir.openFile("mixlib.h", .{});
    defer h_file.close();
    const h_content = try h_file.readToEndAlloc(allocator, 16384);
    defer allocator.free(h_content);

    try std.testing.expect(std.mem.indexOf(u8, h_content, "int32_t add(int32_t a, int32_t b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_content, "double scale(double x)") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_content, "const char* greet(const char* name)") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_content, "bool check(bool flag)") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_content, "void kira_free(void* ptr)") != null);

    // .kl: verify extern declarations and string wrappers
    const kl_file = try tmp_cdir.openFile("mixlib.kl", .{});
    defer kl_file.close();
    const kl_content = try kl_file.readToEndAlloc(allocator, 16384);
    defer allocator.free(kl_content);

    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn add(a: i32, b: i32) -> i32") != null);
    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn scale(x: f64) -> f64") != null);
    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn greet(name: CStr) -> CStr") != null);
    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn check(flag: Bool) -> Bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, kl_content, "fn greet_str(") != null);

    // .json: verify manifest completeness
    const json_file = try tmp_cdir.openFile("mixlib.json", .{});
    defer json_file.close();
    const json_content = try json_file.readToEndAlloc(allocator, 16384);
    defer allocator.free(json_content);

    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"module\": \"mixlib\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"add\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"scale\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"greet\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"name\": \"check\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"i32\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"f64\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"string\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_content, "\"return_type\": \"bool\"") != null);
}

test "main survives writing to a closed pipe" {
    const fds = try compat.pipeFds();
    _ = std.c.close(fds[0]);

    const pid = try compat.posixFork();
    if (pid == 0) {
        // The test runner handles SIGPIPE itself; a fresh process does not.
        const default_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.PIPE, &default_action, null);
        _ = std.c.dup2(fds[1], std.posix.STDOUT_FILENO);
        const argv = [_][*:0]const u8{ "kira", "--help" };
        main(.{ .environ = .empty, .args = .{ .vector = &argv } }) catch std.c._exit(1);
        std.c._exit(0);
    }
    _ = std.c.close(fds[1]);
    try std.testing.expectEqual(@as(i32, 0), compat.posixWaitpid(pid));
}
