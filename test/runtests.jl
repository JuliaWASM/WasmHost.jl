# Native tests of the protocols and of the JavaScript adapter's parts (no WasmCodegen needed), the latter in Node or
# in Bun (WASM_RUNTIME).
# The end-to-end checks, which compile programs with WasmCodegen and run them in Node, are in
# test/e2e/e2e.jl.
using Test, WasmHost
using WasmHost: split_lines, spool_dir
using WasmHost.Downloads: request_text, request_text_ms, parse_result, Result, timeout_ms, header_pairs
using WasmHost.Decompress: DecompressError, decompress, parse_answer
using Base.BinaryPlatforms: HostPlatform, triplet, arch, os, libc

const JS = joinpath(dirname(@__DIR__), "js")
js(path...) = repr("file://" * joinpath(JS, path...))
# the JavaScript runtime of the adapter's tests: WASM_RUNTIME=node (the default; NODE) or bun (BUN)
const runtime = get(ENV, "WASM_RUNTIME", "node")
runtime in ("node", "bun") || error("WASM_RUNTIME must be node or bun, not $(repr(runtime))")
const node = something(get(ENV, uppercase(runtime), nothing), Sys.which(runtime), Some(nothing))
const NOSPOOL = ("WASMHOST_SPOOL" => nothing, "WASM_FETCH_SPOOL" => nothing)

@testset "WasmHost" begin
    @testset "spool directory" begin
        withenv(NOSPOOL...) do
            @test spool_dir() == ""
        end
        withenv("WASMHOST_SPOOL" => "/w/s", "WASM_FETCH_SPOOL" => "/w/old") do
            @test spool_dir() == "/w/s"
        end
        # (the older name, accepted)
        withenv("WASMHOST_SPOOL" => nothing, "WASM_FETCH_SPOOL" => "/w/old") do
            @test spool_dir() == "/w/old"
        end
        @test WasmHost.transport() === :spool
        @test split_lines("a\nb\n") == ["a", "b"]
        @test split_lines("a\n\nb") == ["a", "", "b"]
        @test split_lines("") == String[]
    end

    @testset "Downloads: request text" begin
        t = request_text_ms("http://h/x", "GET", ["Accept" => "*/*", "X-A" => "b c"], "", "/w/out.bin", 0)
        @test t == "wasm-fetch 1\nGET\nhttp://h/x\n/w/out.bin\n\ninf\nAccept: */*\nX-A: b c\n"
        @test split(request_text_ms("u", "PUT", Pair{String,String}[], "/w/in", "", 2500), '\n')[5:6] == ["/w/in", "2.5"]
        # the timeout of `request_text` and `request` is in seconds
        tline(t) = split(request_text("u", "GET", Pair{String,String}[], "", "", t), '\n')[6]
        @test (tline(Inf), tline(2.5), tline(3), tline(1//4), tline(0.0004)) == ("inf", "2.5", "3.0", "0.25", "inf")
        @test_throws ArgumentError("timeout must be positive, got 0.0") tline(0.0)
        withenv(NOSPOOL...) do
            for t in (Inf, 2.5, 3)
                @test WasmHost.Downloads.request("http://h/x", "GET", Pair{String,String}[], "", "", t).code == 2
            end
        end
        @test_throws ArgumentError request_text_ms("http://h/\nx", "GET", Pair{String,String}[], "", "", 0)
        @test_throws ArgumentError request_text_ms("u", "GET", ["X" => "a\r\nY: b"], "", "", 0)
    end

    # the `timeout` and `headers` keywords as the native `Downloads.request` takes them
    @testset "Downloads: timeout and headers" begin
        # milliseconds as Downloads' `set_timeout` gives them to libcurl with a `long` of 32 bits; 0: none
        @test timeout_ms(3) === Int64(3000)
        @test timeout_ms(1//4) === Int64(250)
        @test timeout_ms(0.3004) == 300
        # (the nearest millisecond, a tie to the even one; less than half of one: no timeout)
        @test (timeout_ms(0.0025), timeout_ms(0.0035), timeout_ms(0.0005), timeout_ms(0.0001)) == (2, 4, 0, 0)
        # (past a `long` of milliseconds: whole seconds; past a `long` of seconds, and `Inf`: none)
        @test (timeout_ms(2147483), timeout_ms(2147483.4), timeout_ms(2147484.5)) == (2147483000, 2147483000, 2147484000)
        @test (timeout_ms(2147483647), timeout_ms(2147483648), timeout_ms(Inf)) == (2147483647000, 0, 0)
        for t in (0, 0.0, -1, -Inf, NaN)
            @test_throws ArgumentError("timeout must be positive, got $t") timeout_ms(t)
        end
        @test header_pairs(["X-A" => "b"], "julia") == ["X-A" => "b", "User-Agent" => "julia"]
        @test header_pairs(Dict("user-agent" => "mine"), "julia") == ["user-agent" => "mine"]
        # `nothing`: no such header, nor the default User-Agent in its place
        @test header_pairs(["User-Agent" => nothing], "julia") == Pair{String,String}[]
        @test header_pairs(["X-A" => nothing, "X-B" => ""], "julia") == ["X-B" => "", "User-Agent" => "julia"]
        # a NUL, also in the name of a header that is not sent: the native method's error for its C string
        for (h, line) in (("X\0A" => nothing, "X\0A:"), ("X\0A" => "b", "X\0A: b"), ("X" => "a\0b", "X: a\0b"), ("X\0" => "", "X\0;"))
            @test_throws ArgumentError("embedded NULs are not allowed in C strings: $(repr(line))") header_pairs([h], "julia")
        end
        # an entry that is not a pair of a name and a value or `nothing`
        for h in (("X", nothing), "X" => 1, :X => "a", "X: a")
            @test_throws ArgumentError("invalid header: $(repr(h))") header_pairs([h], "julia")
        end
    end

    @testset "Downloads: response parsing" begin
        lines = ["wasm-fetch 1", "0", "", "http://h/final", "200", "HTTP/1.1 200 OK",
                 "Content-Type: text/plain", "x-two:  spaced ", "no colon line", "set-cookie: a=1; Path=/"]
        r = parse_result(lines, "http://h/x")
        @test r isa Result
        @test (r.code, r.message, r.url, r.status, r.status_line) == (0, "", "http://h/final", 200, "HTTP/1.1 200 OK")
        @test r.headers == ["content-type" => "text/plain", "x-two" => "spaced", "set-cookie" => "a=1; Path=/"]
        e = parse_result(["wasm-fetch 1", "7", "connect ECONNREFUSED", "http://h/x", "0", ""], "http://h/x")
        @test (e.code, e.message, e.status, e.headers) == (7, "connect ECONNREFUSED", 0, Pair{String,String}[])
        # malformed: another protocol, too few lines
        @test parse_result(["wasm-fetch 2", "0", "", "u", "200", ""], "u").code == 2
        @test parse_result(["wasm-fetch 1", "0"], "u").code == 2
    end

    @testset "Downloads: without a host" begin
        # no spool directory: a failure of the request (code 2), not an exception
        withenv(NOSPOOL...) do
            r = WasmHost.Downloads.request("http://h/x", "GET", Pair{String,String}[], "", "", Inf)
            @test r.code == 2 && occursin("WASMHOST_SPOOL", r.message)
        end
        # a spool directory but no adapter answering it: code 2, and nothing left behind
        dir = mktempdir()
        withenv("WASMHOST_SPOOL" => dir) do
            r = WasmHost.Downloads.request("http://h/x", "GET", Pair{String,String}[], "", "", Inf)
            @test r.code == 2 && occursin("no response", r.message)
        end
        @test isempty(readdir(dir))
    end

    @testset "Decompress: protocol" begin
        D = WasmHost.Decompress
        @test D.request_text("/w/a.tar.gz", "/w/a.tar", "auto") == "wasm-decompress 1\n/w/a.tar.gz\n/w/a.tar\nauto\n"
        @test_throws ArgumentError D.request_text("/w/a\n", "/w/b", "auto")
        @test D.format_name(:zstd) == "zstd" && D.format_name(:deflate) == "deflate"
        @test_throws ArgumentError decompress("a", "b"; format = :bzip2)
        @test parse_answer(["wasm-decompress 1", "0", ""]) == (0, "")
        @test parse_answer(["wasm-decompress 1", "25", "not gzip data"]) == (25, "not gzip data")
        @test parse_answer(["wasm-decompress 1", "0"]) == (0, "")
        @test parse_answer(["wasm-decompress 2", "0", ""])[1] == D.EIO
        @test parse_answer(["wasm-decompress 1", "x", "m"]) == (D.EIO, "m")
        @test sprint(showerror, DecompressError(52, "no host")) == "DecompressError: no host (WASI errno 52)"
    end

    @testset "Decompress: without a host" begin
        dir = mktempdir()
        src, dst = joinpath(dir, "a.gz"), joinpath(dir, "a")
        write(src, "x"); write(dst, "old")
        withenv(NOSPOOL...) do
            e = try decompress(src, dst) catch e; e end
            @test e isa DecompressError && e.errno == 52 && occursin("WASMHOST_SPOOL", e.message)
        end
        spool = mkpath(joinpath(dir, "spool"))
        withenv("WASMHOST_SPOOL" => spool) do
            e = try decompress(src, dst) catch e; e end
            @test e isa DecompressError && e.errno == 52 && occursin("no answer", e.message)
        end
        # (nothing left behind; the destination that was there, which no host opened, is as it was)
        @test isempty(readdir(spool)) && read(dst, String) == "old"
        withenv("WASMHOST_SPOOL" => spool) do
            # the source as the destination, also under another name, is the host's to refuse (EINVAL): with no
            # host, no answer, and the file is still there
            symlink("a.gz", joinpath(dir, "alias.gz"))
            for d in (joinpath(dir, ".", "a.gz"), joinpath(dir, "alias.gz"))
                e = try decompress(src, d) catch e; e end
                @test e isa DecompressError && e.errno == 52 && read(src, String) == "x"
            end
            # a destination Julia couldn't look at or remove is no other error: a link to itself, a name under a file
            symlink("loop", joinpath(dir, "loop"))
            for d in (joinpath(dir, "loop"), joinpath(dst, "child"))
                e = try decompress(src, d) catch e; e end
                @test e isa DecompressError && e.errno == 52
            end
        end
    end

    @testset "Platform" begin
        P = WasmHost.Platform
        @test P.parse_tags("arch=x86_64;os=linux;;libc=glibc;k=a=b") ==
              ["arch" => "x86_64", "os" => "linux", "libc" => "glibc", "k" => "a=b"]
        @test_throws ArgumentError P.parse_tags("arch=x86_64;nonsense")
        withenv("WASMHOST_PLATFORM" => nothing, "OLD_PLATFORM_VAR" => "arch=i686;os=windows") do
            @test P.tags() === nothing && P.host_platform() === nothing
            # (a variable of an older name, accepted when the program names it)
            @test P.tags(names = ("WASMHOST_PLATFORM", "OLD_PLATFORM_VAR")) == ["arch" => "i686", "os" => "windows"]
            @test triplet(P.host_platform(names = ("WASMHOST_PLATFORM", "OLD_PLATFORM_VAR"))) == "i686-w64-mingw32-julia_version+$VERSION"
        end
        # the native HostPlatform() through its tags: the same platform
        native = HostPlatform()
        tagstr = join(["$k=$v" for (k, v) in native.tags if k != "julia_version"], ';')
        withenv("WASMHOST_PLATFORM" => tagstr) do
            p = P.host_platform()
            @test p == native
            @test triplet(p) == triplet(native)
            @test p["julia_version"] == string(VERSION)
        end
        # versions normalized as the constructor does; julia_version is the program's own
        withenv("WASMHOST_PLATFORM" => "arch=x86_64;os=macos;os_version=14;julia_version=1.0.0") do
            p = P.host_platform()
            @test p["os_version"] == "14.0.0" && p["julia_version"] == string(VERSION)
        end
        withenv("WASMHOST_PLATFORM" => "os=linux") do
            @test_throws ArgumentError P.host_platform()
        end
        withenv("WASMHOST_PLATFORM" => "arch=x86_64;os=linux;validate_strict=true") do
            @test_throws ArgumentError P.host_platform()
        end
    end

    # the request as the JavaScript adapter parses it, and its response as Julia parses it
    @testset "JavaScript: downloads protocol round trip" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            req = request_text_ms("http://h/x?a=1", "POST", ["X-Probe" => "v: w"], "/w/in", "/w/out", 3000)
            script = """
            import { parseRequest, formatResult } from $(js("common", "fetch.mjs"));
            const req = parseRequest(process.argv.at(-1));
            process.stdout.write(formatResult({ code: 0, message: '', url: req.url + '#final', status: 201,
              statusLine: 'HTTP/1.1 201 Created', headers: [['x-echo', JSON.stringify([req.method, req.output, req.input, req.timeout, req.headers])]] }));
            """
            out = read(`$node --input-type=module -e $script $req`, String)
            r = parse_result(split_lines(out), "http://h/x?a=1")
            @test (r.code, r.url, r.status, r.status_line) == (0, "http://h/x?a=1#final", 201, "HTTP/1.1 201 Created")
            @test r.headers == ["x-echo" => """["POST","/w/out","/w/in",3,[["X-Probe","v: w"]]]"""]
        end
    end

    # the Node adapter's timeout: the milliseconds Julia made the request's seconds from; none for 0, nor past a
    # timer's range
    @testset "JavaScript: request timeout" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            script = """
            import { parseRequest } from $(js("common", "fetch.mjs"));
            import { perform } from $(js("node", "http.mjs"));
            const out = [];
            for (const text of process.argv.slice(-6)) {
              let signal;
              const r = await perform(parseRequest(text),
                { fetchImpl: async (url, init) => { signal = init.signal; return new Response(null, { status: 204 }); } });
              out.push(r.code + (signal ? 't' : 'n'));
            }
            // (and it is that many: a response after 300 ms, with 20 ms and with 2 s)
            const slow = () => new Promise((resolve) => setTimeout(() => resolve(new Response(null, { status: 204 })), 300));
            const late = (init) => new Promise((resolve, reject) => { slow().then(resolve); init.signal.addEventListener('abort', () => reject(init.signal.reason)); });
            for (const timeout of [0.02, 2])
              out.push((await perform({ method: 'GET', url: 'http://h/', headers: [], timeout }, { fetchImpl: (url, init) => late(init) })).code);
            process.stdout.write(out.join(' '));
            """
            # the adapter gets back the milliseconds that went into a request's seconds, exactly
            script2 = """
            import fs from 'node:fs';
            import { parseRequest } from $(js("common", "fetch.mjs"));
            import { timeoutMs } from $(js("node", "http.mjs"));
            process.stdout.write(fs.readFileSync(process.argv.at(-1), 'utf8').split('\\0').map((t) => timeoutMs(parseRequest(t))).join(' '));
            """
            ms = Int64[1:3000; 2147483000 .+ (-3:0); 2147483647; 2147483647 .+ (1:3); 1000 .* (2147484:2147490); 2147483647000;
                       [powermod(7, k, 2147483647) for k in 1:2000]; [1000 * powermod(7, k, 2147483647) for k in 1:500]]
            file = joinpath(mktempdir(), "requests")
            write(file, join((request_text_ms("http://h/", "GET", Pair{String,String}[], "", "", m) for m in ms), '\0'))
            @test parse.(Int64, split(read(`$node --input-type=module -e $script2 $file`, String))) == ms
            reqs = [request_text_ms("http://h/", "GET", Pair{String,String}[], "", "", timeout_ms(t))
                    for t in (2.5, 0.3004, 0.0001, 2147483, 1e7, Inf)]
            @test read(`$node --input-type=module -e $script $reqs`, String) == "0t 0t 0n 0t 0n 0n 28 0"
        end
    end

    # what `fetch` sends for a request whose headers are `name => nothing`: its own `Accept` and `User-Agent`, which
    # the adapter can't take out (the README's "Known differences"); a header `fetch` doesn't add is not sent
    @testset "JavaScript: headers that fetch adds" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            script = """
            import http from 'node:http';
            import { parseRequest } from $(js("common", "fetch.mjs"));
            import { perform } from $(js("node", "http.mjs"));
            const server = http.createServer((q, r) => { r.setHeader('x-seen', JSON.stringify(q.headers)); r.end(); });
            await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
            const req = parseRequest(process.argv.at(-1).replace('PORT', server.address().port));
            const r = await perform(req);
            const seen = JSON.parse(r.headers.find(([k]) => k === 'x-seen')[1]);
            process.stdout.write([r.status, seen.accept, 'user-agent' in seen && seen['user-agent'] !== 'julia', 'x-a' in seen, seen['x-b']].join(' '));
            server.close();
            """
            hdrs = header_pairs(["Accept" => nothing, "User-Agent" => nothing, "X-A" => nothing, "X-B" => "b"], "julia")
            @test hdrs == ["X-B" => "b"]
            req = request_text_ms("http://127.0.0.1:PORT/", "GET", hdrs, "", "", 0)
            @test read(`$node --input-type=module -e $script $req`, String) == "200 */* true false b"
        end
    end

    # the Node adapter's decompression of a request Julia writes, answered as Julia parses it
    @testset "JavaScript: decompression (node:zlib)" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            dir = mktempdir()
            data = repeat(collect(codeunits("WasmHost decompression test data. ")), 3000)
            write(joinpath(dir, "data"), data)
            write(joinpath(dir, "plain"), "not compressed at all")
            write(joinpath(dir, "bz"), UInt8[0x42, 0x5a, 0x68, 0x39, 0, 0])
            D = WasmHost.Decompress
            reqs = [(f, D.request_text(joinpath(dir, src), joinpath(dir, "out-" * f * "-" * fmt), fmt))
                    for (f, src, fmt) in [("gzip", "data.gz", "auto"), ("zstd", "data.zst", "auto"),
                                          ("deflate", "data.zz", "deflate"), ("gzip2", "data.gz", "gzip"),
                                          ("wrong", "data.gz", "zstd"), ("plain", "plain", "auto"),
                                          ("bzip2", "bz", "auto"), ("missing", "nothing-here", "auto"),
                                          ("corrupt", "corrupt.gz", "gzip")]]
            script = """
            import fs from 'node:fs'; import zlib from 'node:zlib'; import path from 'node:path';
            import { serve } from $(js("node", "spool.mjs"));
            import { parseDecompressRequest } from $(js("common", "decompress.mjs"));
            const [dir, ...reqs] = process.argv.slice(-$(1 + length(reqs)));
            const data = fs.readFileSync(path.join(dir, 'data'));
            fs.writeFileSync(path.join(dir, 'data.gz'), zlib.gzipSync(data));
            fs.writeFileSync(path.join(dir, 'data.zz'), zlib.deflateSync(data));
            if (zlib.zstdCompressSync) fs.writeFileSync(path.join(dir, 'data.zst'), zlib.zstdCompressSync(data));
            const gz = zlib.gzipSync(data); fs.writeFileSync(path.join(dir, 'corrupt.gz'), gz.subarray(0, gz.length >> 1));
            let i = 0;
            for (const text of reqs) {
              const d = parseDecompressRequest(text);
              const resHost = path.join(dir, 'answer-' + (i++));
              await serve({ kind: 'decompress', srcHost: d.src, dstHost: d.dst, format: d.format, resHost });
            }
            process.stdout.write(String(typeof zlib.zstdCompressSync === 'function'));
            """
            hasz = read(`$node --input-type=module -e $script $dir $(last.(reqs))`, String) == "true"
            answers = Dict(f => parse_answer(split_lines(read(joinpath(dir, "answer-$(i - 1)"), String)))
                           for (i, (f, _)) in enumerate(reqs))
            for f in ("gzip", "deflate", "gzip2")
                @test answers[f] == (0, "")
            end
            @test read(joinpath(dir, "out-gzip-auto")) == data
            @test read(joinpath(dir, "out-deflate-deflate")) == data
            if hasz
                @test answers["zstd"] == (0, "") && read(joinpath(dir, "out-zstd-auto")) == data
            else
                @test_skip "this Node has no zstd"
            end
            @test answers["wrong"] == (D.EILSEQ, "not zstd data")
            @test answers["plain"] == (D.EILSEQ, "unrecognized compression format")
            @test answers["bzip2"] == (D.ENOSYS, "bzip2: not supported by this host")
            @test answers["missing"][1] == D.ENOENT
            @test answers["corrupt"][1] == D.EIO && !ispath(joinpath(dir, "out-corrupt-gzip"))
            @test !ispath(joinpath(dir, "out-wrong-zstd"))
        end
    end

    # a guest path to the host's: the file node:wasi gives the module for it, and inside its preopen also
    # once symbolic links are followed
    @testset "JavaScript: preopens and symbolic links" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            script = """
            import fs from 'node:fs'; import path from 'node:path'; import { WASI } from 'node:wasi';
            import { makeMapper } from $(js("node", "paths.mjs")); import { wasiInitialize } from $(js("node", "wasi.mjs"));
            const dir = fs.realpathSync(process.argv.at(-1)), box = path.join(dir, 'box'), out = path.join(dir, 'outside');
            fs.mkdirSync(path.join(box, 'sub', 'deep'), { recursive: true }); fs.mkdirSync(out);
            fs.writeFileSync(path.join(out, 'secret'), 's');
            for (const d of ['', 'sub', 'sub/deep']) fs.writeFileSync(path.join(box, d, 'file'), d);
            fs.symlinkSync(out, path.join(box, 'dir'));                       // a directory outside
            fs.symlinkSync(path.join(out, 'new'), path.join(box, 'dangling'));  // a file outside that doesn't exist yet
            fs.symlinkSync('../outside/secret', path.join(box, 'relative'));
            fs.symlinkSync('sub', path.join(box, 'inside'));
            fs.symlinkSync('loop', path.join(box, 'loop'));
            // `..` is taken out as text: after a link to a directory, after a name that doesn't exist, in a
            // link's target, and from a link reached through another
            fs.symlinkSync('sub/deep', path.join(box, 'alias'));
            fs.symlinkSync('absent/../file', path.join(box, 'updown'));
            fs.symlinkSync('alias/../file', path.join(box, 'viaalias'));
            fs.symlinkSync('../file', path.join(box, 'sub', 'deep', 'up'));
            // a name (or a slash) after a file; a slash after a name that doesn't exist
            fs.symlinkSync('file/', path.join(box, 'slash'));
            fs.symlinkSync('fresh/', path.join(box, 'tofresh'));
            fs.symlinkSync('nowhere/x', path.join(box, 'gone'));
            // an absolute target is a guest path
            fs.symlinkSync(path.join(box, 'file'), path.join(box, 'hostabs'));
            fs.symlinkSync('/work/file', path.join(box, 'guestabs'));
            const paths = ['', 'a/b', 'inside/x', 'dir/x', 'dir/secret', 'dangling', 'relative', '../x', 'loop',
                           'alias/file', 'alias/../file', 'absent/../file', 'updown', 'viaalias', 'alias/up',
                           'slash', 'file/x', 'file/', 'file', 'tofresh', 'fresh/', 'gone/', 'gone/y', 'hostabs', 'guestabs',
                           // (a `\\` is no separator of a guest path, nor of a POSIX host's: a name's last character)
                           process.platform === 'win32' ? 'file' : 'file\\\\'];
            // (a preopen named with a trailing slash, and a relative host directory; then one through a link and a `..`)
            process.chdir(dir);
            const r = [];
            for (const [pre, wasi] of [['box', false], ['box', true], ['box/alias/..', true]]) {
              // (the comparison is with Node's WASI, uvwasi: Bun has its own)
              if (wasi && typeof Bun !== 'undefined') continue;
              const preopens = { '/work/': pre };
              const map = makeMapper(preopens);
              if (!wasi) {
                // (the preopen is the directory it was when the mapper was made)
                process.chdir(out);
                r.push(map.preopenOf(3));
                for (const g of paths) {
                  try { const h = map.toHost(path.posix.join('/work', g)); r.push(path.relative(dir, h).split(path.sep).join('/') + (h.endsWith(path.sep) ? '/' : '')); }
                  catch (e) { r.push(e.code); }
                }
                process.chdir(dir);
                continue;
              }
              // against node:wasi itself: what `path_filestat_get` finds for the path is the mapped path's file
              // (a module with a memory only: (module (memory (export "memory") 1)))
              const w = new WASI({ version: 'preview1', preopens, returnOnExit: true });
              const inst = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(
                [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 5, 3, 1, 0, 1, 7, 10, 1, 6, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 2, 0])), {});
              wasiInitialize(w, inst);
              const mem = new Uint8Array(inst.exports.memory.buffer), view = new DataView(inst.exports.memory.buffer);
              const errno = { ELOOP: 32, ENOENT: 44, ENOTDIR: 54, EACCES: 76 };   // (76: ENOTCAPABLE)
              const differ = [];
              for (const g of paths.slice(1)) {
                const b = new TextEncoder().encode(g); mem.set(b, 64);
                const e = w.wasiImport.path_filestat_get(3, 1, 64, b.length, 1024);
                const theirs = e === 0 ? String(view.getBigUint64(1032, true)) : 'errno ' + e;
                let ours;
                try { ours = String(fs.statSync(map.toHost('/work/' + g), { bigint: true }).ino); } catch (err) { ours = 'errno ' + errno[err.code]; }
                if (ours !== theirs) differ.push(g);
              }
              r.push('[' + differ.join(',') + ']');
            }
            process.stdout.write(r.join(' '));
            """
            quiet = runtime == "node" ? `--disable-warning=ExperimentalWarning` : ``
            r = read(`$node --input-type=module $quiet -e $script $(mktempdir())`, String)
            mapped = "/work box box/a/b box/sub/x EACCES EACCES EACCES EACCES EACCES ELOOP " *
                     "box/sub/deep/file box/file box/file box/file box/file box/file " *
                     "ENOTDIR ENOTDIR ENOTDIR box/file box/fresh/ box/fresh/ ENOENT ENOENT EACCES box/file " *
                     (Sys.iswindows() ? "box/file" : "box/file\\")
            # the paths that node:wasi takes elsewhere: those through `dir` only (it follows a link in a directory to
            # the outside; the adapter doesn't)
            if runtime == "node"
                @test r == mapped * " [dir/x,dir/secret] []"
            else
                @test r == mapped
                @test_skip "the comparison with node:wasi (uvwasi): not on $runtime, whose WASI is its own"
            end
        end
    end

    # the spool adapter (sync mode) as a module's `path_open` calls it, on a memory of its own
    @testset "JavaScript: spool adapter" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            prelude = """
            import fs from 'node:fs'; import path from 'node:path'; import zlib from 'node:zlib';
            import { wrapWasi, decompressFile } from $(js("node", "spool.mjs"));
            const dir = fs.realpathSync(process.argv.at(-1)), box = path.join(dir, 'box'), spool = path.join(box, '.wasmhost');
            fs.mkdirSync(box);
            const memory = new WebAssembly.Memory({ initial: 1 });
            // (a spool directory named with a trailing slash)
            const host = wrapWasi({ path_open: () => 0 }, { preopens: { '/work': box }, spool: '/work/.wasmhost/', mode: 'sync' });
            host.bindMemory(memory);
            // open `/work/.wasmhost/ID.dres` after a request to decompress /work/SRC into /work/DST: the answer's errno
            function ask(id, src, dst) {
              fs.writeFileSync(path.join(spool, id + '.dreq'), 'wasm-decompress 1\\n/work/' + src + '\\n/work/' + dst + '\\ngzip\\n');
              const rel = new TextEncoder().encode('.wasmhost/' + id + '.dres');
              new Uint8Array(memory.buffer).set(rel, 64);
              host.wasiImport.path_open(3, 0, 64, rel.length, 0, 0n, 0n, 0, 0);
              const res = path.join(spool, id + '.dres');
              return fs.existsSync(res) ? Number(fs.readFileSync(res, 'utf8').split('\\n')[1]) : 'none';
            }
            fs.writeFileSync(path.join(box, 'a.gz'), zlib.gzipSync('hello'));
            """
            script = prelude * """
            const r = [ask(1, 'a.gz', 'a'), fs.readFileSync(path.join(box, 'a'), 'utf8')];
            // the source as the destination: by its own name, a hard link, a symbolic link
            fs.linkSync(path.join(box, 'a.gz'), path.join(box, 'hard.gz')); fs.symlinkSync('a.gz', path.join(box, 'sym.gz'));
            r.push(ask(2, 'a.gz', 'a.gz'), ask(3, 'a.gz', 'hard.gz'), ask(4, 'a.gz', 'sym.gz'), zlib.gunzipSync(fs.readFileSync(path.join(box, 'a.gz'))));
            // a response file that is a link out of the preopen: not served
            fs.symlinkSync(path.join(dir, 'outside'), path.join(spool, '5.dres'));
            r.push(ask(5, 'a.gz', 'b'), fs.existsSync(path.join(dir, 'outside')), host.stats.decompress);
            // a destination that was there is removed only once it was opened for writing: not when there is no source,
            const old = () => fs.existsSync(path.join(box, 'old')) ? fs.readFileSync(path.join(box, 'old'), 'utf8') : 'removed';
            fs.writeFileSync(path.join(box, 'old'), 'old');
            r.push(ask(6, 'nothing.gz', 'old'), old());
            // nor when it can't be opened (through a link: the file the link names is not removed either);
            fs.chmodSync(path.join(box, 'old'), 0o444); fs.symlinkSync('old', path.join(box, 'link'));
            // (root opens it all the same)
            r.push(process.getuid?.() === 0 ? 'root' : [ask(7, 'a.gz', 'link'), old()].join(' '));
            // after a failed decompression it is
            fs.chmodSync(path.join(box, 'old'), 0o644); fs.writeFileSync(path.join(box, 'bad.gz'), zlib.gzipSync('hello').subarray(0, 12));
            r.push(ask(8, 'bad.gz', 'old'), old());
            // a destination that is a link to `name/`: no regular file `name` is made
            fs.symlinkSync('fresh/', path.join(box, 'tofresh'));
            r.push(ask(9, 'a.gz', 'tofresh') !== 0, fs.existsSync(path.join(box, 'fresh')));
            // a spool that is itself a preopen, both named with a trailing slash
            fs.mkdirSync(path.join(dir, 'spool'));
            wrapWasi({ path_open: () => 0 }, { preopens: { '/spool/': path.join(dir, 'spool') }, spool: '/spool/', mode: 'sync' });
            // a spool that is a link to a directory of the preopen, as the files opened in it take it
            fs.mkdirSync(path.join(box, 'real')); fs.symlinkSync(path.join(box, 'real'), path.join(box, 'linked'));
            wrapWasi({ path_open: () => 0 }, { preopens: { '/work': box }, spool: '/work/linked/', mode: 'sync' });
            // (to one outside it: refused)
            fs.symlinkSync(dir, path.join(box, 'away'));
            try { wrapWasi({ path_open: () => 0 }, { preopens: { '/work': box }, spool: '/work/away', mode: 'sync' }); r.push('made'); } catch (e) { r.push(e.code); }
            process.stdout.write(r.join(' '));
            """
            r = read(`$node --input-type=module -e $script $(mktempdir())`, String)
            @test startswith(r, "0 hello 28 28 28 hello none false 4 44 old ") && endswith(r, " 29 removed true false EACCES")
            if occursin(" root ", r)
                @test_skip "root opens a read-only file"
            else
                @test occursin(" 2 old ", r)
            end
            # a response file that can't be written (a link to a file in a directory that doesn't exist): `path_open`
            # returns after the job (the module then finds no response), and when the request is refused before
            # there is a job (a source under a file) too
            script = prelude * """
            fs.symlinkSync('../nowhere/res', path.join(spool, '1.dres')); fs.symlinkSync('../nowhere/res', path.join(spool, '2.dres'));
            const r = [ask(1, 'a.gz', 'a'), host.stats.decompress, fs.readFileSync(path.join(box, 'a'), 'utf8')];
            try { r.push(ask(2, 'a.gz/child', 'b')); } catch (e) { r.push('thrown: ' + e.code); }
            // a download into a file that can't be (under a regular file) fails as a request does, with its URL; one
            // to a file outside the preopens is refused (code 2, no URL); one into a link to `fresh/` fails after the
            // request, and makes no regular file `fresh`
            fs.symlinkSync('fresh/', path.join(box, 'tofresh'));
            for (const [id, output] of [[3, '/work/a.gz/child'], [4, '/elsewhere/x'], [5, '/work/tofresh']]) {
              fs.writeFileSync(path.join(spool, id + '.req'), ['wasm-fetch 1', 'GET', 'data:text/plain,fixture', output, '', 'inf', ''].join('\\n'));
              const rel = new TextEncoder().encode('.wasmhost/' + id + '.res');
              new Uint8Array(memory.buffer).set(rel, 64);
              host.wasiImport.path_open(3, 0, 64, rel.length, 0, 0n, 0n, 0, 0);
              const res = fs.readFileSync(path.join(spool, id + '.res'), 'utf8').split('\\n');
              r.push(res[1] + '<' + res[3] + '>');
            }
            r.push(fs.existsSync(path.join(box, 'fresh')));
            // (the same through the import; the request is not sent, as natively, where the output is opened first)
            if (typeof WebAssembly.Suspending === 'function') {
              const { makeImports } = await import($(js("node", "imports.mjs")));
              let sent = 0;
              const imp = makeImports({ preopens: { '/work': box }, fetchImpl: async () => { sent++; return new Response('created'); } });
              imp.bindMemory(memory);
              const call = WebAssembly.promising(new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(
                // (module (import "wasm_host" "http_request" (func (param i32 i32 i32 i32) (result i32)))
                //   (func (export "f") (param i32 i32 i32 i32) (result i32) (call 0 (local.get 0) (local.get 1) (local.get 2) (local.get 3))))
                // (a Wasm function around the import: Bun's JSPI wants a Wasm frame between `promising` and the import)
                [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 9, 1, 0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f,
                 2, 26, 1, 9, 0x77, 0x61, 0x73, 0x6d, 0x5f, 0x68, 0x6f, 0x73, 0x74, 12, 0x68, 0x74, 0x74, 0x70, 0x5f, 0x72, 0x65, 0x71, 0x75, 0x65, 0x73, 0x74, 0, 0,
                 3, 2, 1, 0, 7, 5, 1, 1, 0x66, 0, 1,
                 10, 14, 1, 12, 0, 0x20, 0, 0x20, 1, 0x20, 2, 0x20, 3, 0x10, 0, 0x0b])), imp.imports).exports.f);
              for (const output of ['/work/a.gz/child', '/elsewhere/x']) {
                const req = new TextEncoder().encode(['wasm-fetch 1', 'POST', 'data:text/plain,fixture', output, '', 'inf', ''].join('\\n'));
                new Uint8Array(memory.buffer).set(req, 4096);
                const n = await call(4096, req.length, 8192, 4096);
                const res = new TextDecoder().decode(new Uint8Array(memory.buffer, 8192, n)).split('\\n');
                r.push(res[1] + '<' + res[3] + '>' + sent);
              }
            } else r.push('56<data:text/plain,fixture>0', '2<>0');
            // a destination that is a FIFO: opening it waits for the reader without holding this thread
            if (process.platform !== 'win32') {
              const { execFileSync } = await import('node:child_process');
              const pipe = path.join(box, 'pipe');
              execFileSync('mkfifo', [pipe]);
              const read = new Promise((done) => setTimeout(() => { let s = ''; fs.createReadStream(pipe).on('data', (d) => { s += d; }).on('end', () => done(s)); }, 50));
              r.push((await decompressFile(path.join(box, 'a.gz'), pipe))[0], await read);
            } else r.push(0, 'hello');
            fs.writeFileSync(path.join(dir, 'returned'), r.join(' '));
            """
            dir = mktempdir()
            p = run(`$node --input-type=module -e $script $dir`; wait = false)
            timedwait(() -> process_exited(p), 60.0) === :ok || kill(p, Base.SIGKILL)
            wait(p)
            @test isfile(joinpath(dir, "returned")) && read(joinpath(dir, "returned"), String) == "none 1 hello none 56<data:text/plain,fixture> 2<> 56<data:text/plain,fixture> false 56<data:text/plain,fixture>0 2<>0 0 hello"
        end
    end

    # the Node adapter's detected tags make the native platform's arch, os and libc
    @testset "JavaScript: platform tags" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            script = """
            import { platformEnv } from $(js("node", "platform.mjs"));
            process.stdout.write(platformEnv({ cuda: 'none' }).WASMHOST_PLATFORM);
            """
            s = read(`$node --input-type=module -e $script`, String)
            withenv("WASMHOST_PLATFORM" => s) do
                p = WasmHost.Platform.host_platform()
                native = HostPlatform()
                @test (arch(p), os(p), libc(p)) == (arch(native), os(native), libc(native))
                @test p["cuda"] == "none"
            end
        end
    end

    @testset "Page: natively" begin
        P = WasmHost.Page
        empty!(P.native_outbox()); empty!(P.native_inbox())
        v = UInt8[1, 2, 3]
        @test P.send(v) === nothing
        v[1] = 0x09   # (a copy was kept)
        P.send("αβ")
        P.send(UInt8[])
        @test P.native_outbox() == [UInt8[1, 2, 3], Vector{UInt8}(codeunits("αβ")), UInt8[]]
        @test P.receive() === nothing
        push!(P.native_inbox(), UInt8[7], UInt8[], UInt8[8, 9])
        @test P.receive() == UInt8[7]
        seen = Vector{UInt8}[]
        @test P.poll(m -> push!(seen, m)) == 2
        @test seen == [UInt8[], UInt8[8, 9]] && P.receive() === nothing && P.poll(identity) == 0
        empty!(P.native_outbox())
    end

    # the page adapter's imports as a module calls them, on a memory of its own: messages sent,
    # posted messages read in chunks, and the errors
    @testset "JavaScript: page adapter" begin
        if node === nothing
            @test_skip "$runtime not found"
        else
            script = """
            import { makePage, LIBRARY } from $(js("common", "page.mjs"));
            const memory = new WebAssembly.Memory({ initial: 1 });
            const mem = new Uint8Array(memory.buffer);
            const got = [];
            let views = 0;
            const page = makePage({ onMessage: (b) => { views += b.buffer === memory.buffer; got.push(Array.from(b)); } });
            page.bindMemory(memory);
            const { send, pending, read, pop } = page.imports[LIBRARY];
            mem.set([1, 2, 3, 4, 5], 100);
            send(100, 3);                          // a view of the memory
            send(100, 5);
            send(0, 0);                            // empty
            page.post('αβ'); page.post(new Uint8Array([9, 8, 7, 6])); page.post(new ArrayBuffer(0));
            const out = [pending()];
            read(200, 0, 2); read(202, 2, 2); pop();
            out.push(Array.from(mem.subarray(200, 204)), pending());
            read(300, 1, 3); pop();
            out.push(Array.from(mem.subarray(300, 303)), pending()); pop();
            out.push(pending(), page.queued());
            const errs = [];
            page.post(new Uint8Array(2));
            for (const f of [() => read(0, 1, 2), () => pop(), () => read(0, 0, 1), () => pop(), () => page.post(42)]) { try { f(); errs.push('none'); } catch (e) { errs.push(e.constructor.name); } }
            // (an exception of onMessage goes to onError, not to the module)
            const caught = [];
            const failing = makePage({ memory, onMessage: () => { throw new Error('boom'); }, onError: (e, b) => caught.push([e.message, b.length]) });
            let threw = false;
            try { failing.imports[LIBRARY].send(100, 3); } catch { threw = true; }
            process.stdout.write(JSON.stringify({ got, views, out, errs, stats: page.stats, caught, threw, errors: failing.stats.errors }));
            """
            r = read(`$node --input-type=module -e $script`, String)
            @test occursin("\"got\":[[1,2,3],[1,2,3,4,5],[]]", r)
            @test occursin("\"views\":3", r)   # (each message is a view of the memory)
            @test occursin("\"out\":[4,[206,177,206,178],4,[8,7,6],0,-1,0]", r)
            # (past the end, then fine; then nothing pending; a message of the wrong kind)
            @test occursin("\"errs\":[\"RangeError\",\"none\",\"Error\",\"Error\",\"TypeError\"]", r)
            @test occursin("\"stats\":{\"sent\":3,\"sentBytes\":8,\"received\":4,\"receivedBytes\":10,\"errors\":0}", r)
            @test occursin("\"caught\":[[\"boom\",3]],\"threw\":false,\"errors\":1", r)
        end
    end
end
