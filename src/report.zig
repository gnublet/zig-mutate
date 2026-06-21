//! Phase 4: reporting & CI output. Renders a Summary as a terminal report (with
//! per-file breakdown), machine-readable JSON, a self-contained HTML page, and
//! GitHub Actions annotations for surviving mutants.

const std = @import("std");
const runner = @import("runner.zig");

pub const Meta = struct {
    project: []const u8,
    target: []const u8,
};

const FileStats = struct {
    file: []const u8,
    killed: usize = 0,
    survived: usize = 0,
    timeout: usize = 0,
    no_compile: usize = 0,

    fn scored(s: FileStats) usize {
        return s.killed + s.survived + s.timeout;
    }
    fn score(s: FileStats) ?f64 {
        const d = s.scored();
        if (d == 0) return null;
        return @as(f64, @floatFromInt(s.killed + s.timeout)) / @as(f64, @floatFromInt(d));
    }
    fn add(s: *FileStats, c: runner.Classification) void {
        switch (c) {
            .killed => s.killed += 1,
            .survived => s.survived += 1,
            .timeout => s.timeout += 1,
            .no_compile => s.no_compile += 1,
        }
    }
};

/// Small buffered text builder over an ArrayList(u8).
const Out = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),

    fn raw(o: Out, s: []const u8) !void {
        try o.list.appendSlice(o.gpa, s);
    }
    fn print(o: Out, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(o.gpa, fmt, args);
        defer o.gpa.free(s);
        try o.list.appendSlice(o.gpa, s);
    }
};

// ---------------------------------------------------------------- terminal ---

/// Human-readable report to stderr (via std.debug.print). Results are assumed
/// sorted by (file, line) — the runner guarantees this.
pub fn terminal(summary: runner.Summary, meta: Meta) void {
    std.debug.print("\nmutants:\n", .{});
    for (summary.results) |r| {
        std.debug.print("  {s}:{d:<4} {s:<20} {s}\n", .{
            r.file, r.line, r.label, r.classification.label(),
        });
    }

    std.debug.print("\nper file:\n", .{});
    var it = FileIterator{ .results = summary.results };
    while (it.next()) |grp| {
        const st = grp.stats;
        if (st.score()) |s| {
            std.debug.print("  {s:<24} {d:>3.0}%  ({d}/{d} killed)\n", .{
                st.file, s * 100.0, st.killed + st.timeout, st.scored(),
            });
        } else {
            std.debug.print("  {s:<24}  n/a  ({d} no-compile)\n", .{ st.file, st.no_compile });
        }
    }
    _ = meta;

    std.debug.print("\nsummary: {d} killed, {d} survived, {d} timeout, {d} no-compile", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile,
    });
    if (summary.suppressed != 0) std.debug.print(", {d} suppressed", .{summary.suppressed});
    std.debug.print(" ({d} worker(s))\n", .{summary.workers});

    if (summary.score()) |s| {
        std.debug.print("mutation score: {d:.1}% ({d}/{d} scored mutants)\n", .{
            s * 100.0, summary.killed + summary.timeout, summary.scored(),
        });
    } else {
        std.debug.print("mutation score: n/a (no scorable mutants)\n", .{});
    }
}

// -------------------------------------------------------------------- JSON ---

pub fn writeJson(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    meta: Meta,
    summary: runner.Summary,
) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    try o.raw("{\n  \"project\": ");
    try jsonStr(o, meta.project);
    try o.raw(",\n  \"target\": ");
    try jsonStr(o, meta.target);
    try o.print(",\n  \"workers\": {d},\n", .{summary.workers});
    if (summary.score()) |s| {
        try o.print("  \"score\": {d:.4},\n", .{s});
    } else {
        try o.raw("  \"score\": null,\n");
    }
    try o.print("  \"totals\": {{ \"killed\": {d}, \"survived\": {d}, \"timeout\": {d}, \"no_compile\": {d}, \"suppressed\": {d} }},\n", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile, summary.suppressed,
    });

    try o.raw("  \"files\": [\n");
    var it = FileIterator{ .results = summary.results };
    var first_file = true;
    while (it.next()) |grp| {
        if (!first_file) try o.raw(",\n");
        first_file = false;
        const st = grp.stats;
        try o.raw("    { \"file\": ");
        try jsonStr(o, st.file);
        try o.print(", \"killed\": {d}, \"survived\": {d}, \"timeout\": {d}, \"no_compile\": {d}, ", .{
            st.killed, st.survived, st.timeout, st.no_compile,
        });
        if (st.score()) |s| try o.print("\"score\": {d:.4}", .{s}) else try o.raw("\"score\": null");
        try o.raw(",\n      \"mutants\": [\n");
        for (grp.items, 0..) |r, i| {
            if (i != 0) try o.raw(",\n");
            try o.print("        {{ \"line\": {d}, \"operator\": ", .{r.line});
            try jsonStr(o, r.label);
            try o.print(", \"result\": \"{s}\" }}", .{@tagName(r.classification)});
        }
        try o.raw("\n      ]\n    }");
    }
    try o.raw("\n  ]\n}\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

fn jsonStr(o: Out, s: []const u8) !void {
    try o.raw("\"");
    for (s) |c| switch (c) {
        '"' => try o.raw("\\\""),
        '\\' => try o.raw("\\\\"),
        '\n' => try o.raw("\\n"),
        '\r' => try o.raw("\\r"),
        '\t' => try o.raw("\\t"),
        // Escape '<' so embedded source can't break out of an HTML <script>.
        '<' => try o.raw("\\u003c"),
        else => if (c < 0x20) try o.print("\\u{x:0>4}", .{c}) else try o.list.append(o.gpa, c),
    };
    try o.raw("\"");
}

// -------------------------------------------------------------------- HTML ---

pub fn writeHtml(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    meta: Meta,
    summary: runner.Summary,
) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    try o.raw(html_head);
    try emitData(o, meta, summary);
    try o.raw(html_script);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

/// Emit `const DATA = {...}` with project metadata, totals, and — per mutated
/// file — its full source plus every mutant's line/column/original/replacement
/// and result. The client JS turns this into the interactive view.
fn emitData(o: Out, meta: Meta, summary: runner.Summary) !void {
    try o.raw("<script>\nconst DATA = {\n");
    try o.raw("\"project\":");
    try jsonStr(o, meta.project);
    try o.raw(",\"target\":");
    try jsonStr(o, meta.target);
    try o.print(",\"workers\":{d}", .{summary.workers});
    if (summary.score()) |s| try o.print(",\"score\":{d:.4}", .{s}) else try o.raw(",\"score\":null");
    try o.print(",\"totals\":{{\"killed\":{d},\"survived\":{d},\"timeout\":{d},\"no_compile\":{d},\"suppressed\":{d}}}", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile, summary.suppressed,
    });

    try o.raw(",\"files\":[\n");
    for (summary.sources, 0..) |src, fi| {
        if (fi != 0) try o.raw(",\n");
        try o.raw("{\"path\":");
        try jsonStr(o, src.file);
        try o.raw(",\"source\":");
        try jsonStr(o, src.source);
        try o.raw(",\"mutants\":[");
        var first = true;
        for (summary.results) |r| {
            if (!std.mem.eql(u8, r.file, src.file)) continue;
            if (!first) try o.raw(",");
            first = false;
            try o.print("{{\"line\":{d},\"col\":{d},\"op\":", .{ r.line, columnOf(src.source, r.byte_start) });
            try jsonStr(o, r.label);
            try o.raw(",\"orig\":");
            try jsonStr(o, src.source[r.byte_start..r.byte_end]);
            try o.raw(",\"repl\":");
            try jsonStr(o, r.replacement);
            try o.print(",\"status\":\"{s}\"}}", .{@tagName(r.classification)});
        }
        try o.raw("]}");
    }
    try o.raw("\n]};\n</script>\n");
}

/// 0-based byte column of `offset` within its line.
fn columnOf(source: []const u8, offset: usize) usize {
    var i = offset;
    var c: usize = 0;
    while (i > 0 and source[i - 1] != '\n') : (i -= 1) c += 1;
    return c;
}

const html_head =
    \\<!doctype html><html lang="en"><head><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>zig-mutate report</title>
    \\<style>
    \\/* dark theme: killed = toxic green, survived = alarm red, on a bunker-grey base */
    \\:root{--bg:#0a0d0a;--bg2:#060806;--panel:#0e120c;--panel2:#080b07;--fg:#c2cdb0;
    \\--sub:#6c7a5c;--border:#27331f;--killed:#86c232;--survived:#e23b2e;--timeout:#e0a52b;
    \\--nocompile:#525c47;--toxic:#a4d233;--hazard:#e6c200}
    \\*{box-sizing:border-box}
    \\body{margin:0;font:14px ui-monospace,"SFMono-Regular",Menlo,Consolas,monospace;
    \\color:var(--fg);display:flex;height:100vh;overflow:hidden;
    \\background:radial-gradient(120% 120% at 50% -10%,#11160e 0,var(--bg) 55%,var(--bg2) 100%)}
    \\#sidebar{width:312px;min-width:312px;background:linear-gradient(var(--panel),var(--panel2));
    \\border-right:1px solid var(--border);overflow:auto;padding:1rem 1rem 2rem}
    \\#main{flex:1;overflow:auto;padding:1.1rem 1.6rem}
    \\.brand{font-weight:700;letter-spacing:2px;text-transform:uppercase;color:var(--toxic);
    \\font-size:13px;display:flex;align-items:center;gap:.5rem;padding-bottom:.7rem;
    \\border-bottom:3px solid transparent;
    \\border-image:repeating-linear-gradient(45deg,var(--hazard) 0 11px,#0a0a0a 11px 22px) 3;
    \\text-shadow:0 0 12px #a4d23355}
    \\.proj{font-weight:700;margin-top:1rem;letter-spacing:.5px}
    \\.proj .mut{color:var(--sub);font-weight:400}
    \\.bigscore{font-size:2.3rem;font-weight:800;margin:.25rem 0;color:var(--toxic);
    \\letter-spacing:1px;text-shadow:0 0 16px #a4d23344}
    \\.counts{color:var(--sub);font-size:11.5px;margin-bottom:1.1rem;letter-spacing:.3px}
    \\.file{padding:.45rem .55rem;border:1px solid transparent;border-radius:4px;cursor:pointer;margin-bottom:.25rem}
    \\.file:hover{background:#141a10;border-color:var(--border)}
    \\.file.active{background:#161d11;border-color:var(--toxic);box-shadow:inset 2px 0 0 var(--toxic)}
    \\.file .fn{font-size:12.5px;word-break:break-all;color:var(--fg)}
    \\.file .meta{display:flex;gap:.5rem;color:var(--sub);font-size:11.5px;margin-top:.2rem}
    \\.file .surv{color:var(--survived);font-weight:700;text-shadow:0 0 8px #e23b2e66}
    \\.bar{height:5px;border-radius:2px;background:#0a0d08;border:1px solid var(--border);
    \\margin-top:.35rem;overflow:hidden}
    \\.bar>i{display:block;height:100%;background:linear-gradient(90deg,#4f7a1e,var(--killed));
    \\box-shadow:0 0 8px #86c23288}
    \\.path{color:var(--sub);margin-bottom:.7rem;letter-spacing:.5px;
    \\border-left:3px solid var(--toxic);padding-left:.6rem}
    \\pre.code{font:13px/1.6 ui-monospace,Menlo,Consolas,monospace;background:var(--panel2);
    \\border:1px solid var(--border);border-radius:6px;padding:1rem;overflow:auto;white-space:pre;tab-size:4;
    \\box-shadow:inset 0 0 60px #0006}
    \\.ln{color:#3c4633;user-select:none;display:inline-block;width:3em;text-align:right;
    \\margin-right:1.2em;border-right:1px solid var(--border);padding-right:.5em}
    \\.marker{cursor:pointer;font-weight:700;font-size:11px;vertical-align:middle;padding:0 1px;
    \\transition:transform .1s,text-shadow .1s}
    \\.marker:hover{transform:scale(1.6)}
    \\.m-killed{color:var(--killed);text-shadow:0 0 6px #86c23266}
    \\.m-survived{color:var(--survived);text-shadow:0 0 7px var(--survived);animation:pulse 1.4s ease-in-out infinite}
    \\.m-timeout{color:var(--timeout);text-shadow:0 0 6px #e0a52b66}
    \\.m-no_compile{color:var(--nocompile)}
    \\@keyframes pulse{0%,100%{opacity:1}50%{opacity:.45}}
    \\.popup{position:fixed;z-index:20;background:var(--panel);border:1px solid var(--toxic);
    \\border-radius:6px;padding:.4rem .8rem;max-width:580px;font-size:13px;
    \\box-shadow:0 12px 40px #000c,0 0 0 1px #0008}
    \\.popup .mut{padding:.55rem 0;border-top:1px dashed var(--border)}
    \\.popup .mut:first-child{border-top:0}
    \\.badge{font-size:10px;padding:1px 7px;border-radius:2px;font-weight:700;text-transform:uppercase;letter-spacing:.5px}
    \\.b-killed{background:#1c2c12;color:var(--killed);border:1px solid #3a5420}
    \\.b-survived{background:#2e0f0c;color:var(--survived);border:1px solid #5a221c}
    \\.b-timeout{background:#2e2510;color:var(--timeout);border:1px solid #50421c}
    \\.b-no_compile{background:#1a1e15;color:var(--nocompile);border:1px solid var(--border)}
    \\.op{color:var(--sub);margin-left:.45rem}
    \\.diff{margin-top:.4rem;white-space:pre-wrap;color:var(--sub)}
    \\.diff .orig{color:var(--survived)}.diff .repl{color:var(--killed)}
    \\.hint{color:var(--sub);font-size:11.5px;margin:1rem 0 0;letter-spacing:.3px}
    \\::-webkit-scrollbar{width:11px;height:11px}::-webkit-scrollbar-thumb{background:#27331f;border-radius:6px}
    \\::-webkit-scrollbar-track{background:#070907}
    \\</style></head><body>
    \\<aside id="sidebar"><div class="brand">zig-mutate</div>
    \\<div id="summary"></div><div id="files"></div>
    \\<p class="hint">Click a &#9679; marker to see its mutants.</p></aside>
    \\<main id="main"></main>
    \\<div id="popup" class="popup" hidden></div>
    \\
;

const html_script =
    \\<script>
    \\const RANK={survived:3,timeout:2,killed:1,no_compile:0};
    \\const esc=s=>s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
    \\let GROUPS={};
    \\function fileCounts(f){const c={killed:0,survived:0,timeout:0,no_compile:0};
    \\f.mutants.forEach(m=>c[m.status]++);const sc=c.killed+c.survived+c.timeout;
    \\c.score=sc?(c.killed+c.timeout)/sc:null;return c;}
    \\function renderSidebar(){const t=DATA.totals;
    \\const sc=DATA.score==null?'n/a':(DATA.score*100).toFixed(1)+'%';
    \\document.getElementById('summary').innerHTML=
    \\'<div class=proj>'+esc(DATA.project)+' <span class=mut>'+esc(DATA.target)+'</span></div>'+
    \\'<div class=bigscore>'+sc+'</div>'+
    \\'<div class=counts>'+t.killed+' killed &middot; '+t.survived+' survived &middot; '+
    \\t.no_compile+' no-compile'+(t.suppressed?' &middot; '+t.suppressed+' suppressed':'')+'</div>';
    \\const fl=document.getElementById('files');fl.innerHTML='';
    \\DATA.files.forEach((f,i)=>{const c=fileCounts(f);
    \\const pct=c.score==null?null:Math.round(c.score*100);
    \\const d=document.createElement('div');d.className='file'+(i===0?' active':'');d.dataset.i=i;
    \\d.innerHTML='<div class=fn>'+esc(f.path)+'</div><div class=meta><span>'+
    \\(pct==null?'n/a':pct+'%')+'</span>'+(c.survived?'<span class=surv>'+c.survived+' survived</span>':'')+
    \\'</div><div class=bar><i style="width:'+(pct==null?0:pct)+'%"></i></div>';
    \\d.onclick=()=>selectFile(i);fl.appendChild(d);});}
    \\function selectFile(i){document.querySelectorAll('.file').forEach(e=>
    \\e.classList.toggle('active',+e.dataset.i===i));renderCode(DATA.files[i]);hidePopup();}
    \\function renderCode(f){GROUPS={};
    \\f.mutants.forEach(m=>{const k=m.line+':'+m.col;(GROUPS[k]=GROUPS[k]||[]).push(m);});
    \\const byLine={};Object.keys(GROUPS).forEach(k=>{const p=k.split(':');const ln=+p[0],col=+p[1];
    \\(byLine[ln]=byLine[ln]||[]).push({col,key:k,group:GROUPS[k]});});
    \\const lines=f.source.split('\n');let html='';
    \\for(let li=0;li<lines.length;li++){const ln=li+1,text=lines[li];let row='',pos=0;
    \\const ms=(byLine[ln]||[]).sort((a,b)=>a.col-b.col);
    \\ms.forEach(mk=>{const col=Math.min(mk.col,text.length);row+=esc(text.slice(pos,col));
    \\const worst=mk.group.reduce((w,m)=>RANK[m.status]>RANK[w]?m.status:w,'no_compile');
    \\row+='<span class="marker m-'+worst+'" data-key="'+mk.key+'" title="'+mk.group.length+
    \\' mutant(s)">&#9679;</span>';pos=col;});
    \\row+=esc(text.slice(pos));html+='<span class=ln>'+ln+'</span>'+row+'\n';}
    \\const main=document.getElementById('main');
    \\main.innerHTML='<div class=path>'+esc(f.path)+'</div><pre class=code>'+html+'</pre>';
    \\main.querySelectorAll('.marker').forEach(el=>el.onclick=e=>{e.stopPropagation();
    \\showPopup(el,GROUPS[el.dataset.key]);});}
    \\function showPopup(el,group){const p=document.getElementById('popup');
    \\p.innerHTML=group.map(m=>'<div class=mut><span class="badge b-'+m.status+'">'+
    \\m.status.replace('_','-')+'</span><span class=op>'+esc(m.op)+'</span>'+
    \\'<div class=diff><span class=orig>'+esc(m.orig)+'</span> &rarr; <span class=repl>'+
    \\esc(m.repl||'(deleted)')+'</span></div></div>').join('');
    \\p.hidden=false;const r=el.getBoundingClientRect();
    \\p.style.left=Math.max(8,Math.min(r.left,window.innerWidth-p.offsetWidth-16))+'px';
    \\p.style.top=(r.bottom+6)+'px';}
    \\function hidePopup(){document.getElementById('popup').hidden=true;}
    \\document.addEventListener('click',hidePopup);
    \\document.getElementById('popup').addEventListener('click',e=>e.stopPropagation());
    \\renderSidebar();if(DATA.files.length)selectFile(0);
    \\</script></body></html>
    \\
;

// ------------------------------------------------------- GitHub annotations ---

/// Emit `::warning::` workflow commands for each surviving mutant to stdout,
/// where GitHub Actions reads them. File paths are made repo-relative by
/// prefixing the project dir.
pub fn githubAnnotations(gpa: std.mem.Allocator, io: std.Io, meta: Meta, summary: runner.Summary) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    for (summary.results) |r| {
        if (r.classification != .survived) continue;
        try o.print("::warning file={s}/{s},line={d}::Surviving mutant: {s}\n", .{
            meta.project, r.file, r.line, r.label,
        });
    }
    if (buf.items.len != 0) try std.Io.File.stdout().writeStreamingAll(io, buf.items);
}

// --------------------------------------------------------------- internal ---

/// Iterates contiguous same-file runs of results (which the runner sorts by
/// file), yielding the slice and aggregated stats for each file.
const FileIterator = struct {
    results: []const runner.MutantResult,
    i: usize = 0,

    const Group = struct { items: []const runner.MutantResult, stats: FileStats };

    fn next(it: *FileIterator) ?Group {
        if (it.i >= it.results.len) return null;
        const start = it.i;
        const file = it.results[start].file;
        var stats = FileStats{ .file = file };
        while (it.i < it.results.len and std.mem.eql(u8, it.results[it.i].file, file)) : (it.i += 1) {
            stats.add(it.results[it.i].classification);
        }
        return .{ .items = it.results[start..it.i], .stats = stats };
    }
};

test "FileIterator groups contiguous files and aggregates per-file scores" {
    const r = struct {
        fn mk(file: []const u8, line: usize, c: runner.Classification) runner.MutantResult {
            return .{ .file = file, .label = "x", .line = line, .byte_start = 0, .byte_end = 0, .replacement = "", .classification = c };
        }
    }.mk;
    const results = [_]runner.MutantResult{
        r("a.zig", 1, .killed),
        r("a.zig", 2, .survived),
        r("b.zig", 1, .killed),
        r("b.zig", 2, .no_compile),
    };
    var it = FileIterator{ .results = &results };

    const a = it.next().?;
    try std.testing.expectEqualStrings("a.zig", a.stats.file);
    try std.testing.expectEqual(@as(usize, 2), a.items.len);
    try std.testing.expectEqual(@as(f64, 0.5), a.stats.score().?); // 1 killed / 2 scored

    const b = it.next().?;
    try std.testing.expectEqualStrings("b.zig", b.stats.file);
    try std.testing.expectEqual(@as(f64, 1.0), b.stats.score().?); // no_compile excluded

    try std.testing.expect(it.next() == null);
}
