#!/usr/bin/env bash
#===============================================================================
# linux-deeplink.sh -- fix `wispr-flow:` deep-link handling on Linux in the
# Wispr Flow main bundle (.webpack/main/index.js), for BOTH argv delivery
# paths: cold start and the already-running (second-instance) app.
#
# WHY THIS PATCH EXISTS
# ---------------------
# Wispr Flow registers itself as the `wispr-flow:` protocol handler
# (setAsDefaultProtocolClient("wispr-flow")) and routes inbound deep links to a
# dispatcher (the minified `L(...)`). There are THREE delivery paths:
#
#   * macOS  -> the `open-url` Electron event (handled, platform-correct).
#   * COLD START (app not yet running) -> on Windows AND Linux the OS launches
#       the app with the `wispr-flow:` URL appended to process.argv. The bundle
#       parses it out at startup with:
#
#         if(<isWin32>){
#           const e=B(process.argv.find(e=>
#             e.startsWith("wispr-flow:")||e.startsWith("wispr-flow/")));
#           e&&L(e);
#         }
#
#   * ALREADY RUNNING -> a second launch forwards its argv to the primary via
#       Electron's `second-instance` event, whose handler scans that argv the
#       same way -- and that scan is wrapped in the SAME win32 gate:
#
#         ...);else{if(<isWin32>){
#           const e=B(r.find(e=>
#             e.startsWith("wispr-flow:")||e.startsWith("wispr-flow/")));
#           if(e)return void L(e)
#         } /* falls through to "focus the Hub" */
#
# Both gates are win32 ONLY. macOS doesn't need them (it uses open-url), but
# Linux DOES -- Linux delivers protocol URLs via argv just like Windows, on
# both paths. Unpatched, a `wispr-flow:` link is silently dropped at cold
# start, and while the app is running it degrades to "focus the Hub window"
# with the URL payload thrown away. That is the bug (both halves of it).
#
# Confirmed against the shipped minified bytes (extract/.../main/index.js):
#   ...quitting"),void e.app.quit();if(f.H8){const e=B(process.argv.find(
#       e=>e.startsWith("wispr-flow:")||e.startsWith("wispr-flow/")));e&&L(e)}
#       e.app.on("second-instance",(t,r)=>{...
#       `Ignoring second-instance from Squirrel event: ${i}`);else{
#       if(f.H8){const e=B(r.find(e=>e.startsWith("wispr-flow:")||
#       e.startsWith("wispr-flow/")));if(e)return void L(e)}...
# where `f.H8` resolves to the win32 flag (`H8:()=>c` with
# `c="win32"===process.platform`; cf. `d.H8?"windows":d.tD?"macos"` and the
# `tD`=darwin flag used by helper-resolver.sh).
#
# THE PATCH (surgical, two sites)
# -------------------------------
# Widen the win32 guard at BOTH sites, so Linux is included:
#
#   if(f.H8){const e=B(process.argv.find(...
#     becomes
#   if(f.H8||"linux"===process.platform){/*WISPR_LINUX_DEEPLINK*/const e=B(...
#
#   else{if(f.H8){const e=B(r.find(...
#     becomes
#   else{if(f.H8||"linux"===process.platform){/*WISPR_LINUX_DEEPLINK_SI*/...
#
# Anchors (developer strings, not minified names -- both survive
# re-minification):
#   * cold start: `process.argv.find` (a stable developer API call, unique in
#     the bundle) followed by the `wispr-flow:` scheme literal.
#   * second-instance: the logged template literal `Ignoring second-instance
#     from Squirrel event: ${...}` followed by the same argv-scan shape on the
#     forwarded argv array.
# The win32 flag accessor (`f.H8` today) churns between releases, so each site
# reads it back out of its own match rather than hardcoding it. Both sites are
# validated (exactly one match each, unless already carrying their marker)
# BEFORE any byte is written, so a bundle whose layout changed fails loudly
# instead of shipping half-patched. This cannot regress Windows (the win32
# flag still wins) or macOS (neither clause is true; open-url is unaffected).
#
# Usage: linux-deeplink.sh [path-to-.webpack/main/index.js]
#===============================================================================
set -euo pipefail

BUNDLE="${1:-}"
if [[ -z "$BUNDLE" ]]; then
	# default to the in-repo extracted bundle
	BUNDLE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
	BUNDLE="$BUNDLE/extract/app/.webpack/main/index.js"
fi

if [[ ! -f "$BUNDLE" ]]; then
	echo "ERROR: bundle not found: $BUNDLE" >&2
	exit 1
fi

# --- Idempotency guard --------------------------------------------------------
# Per-site markers: a bundle patched by an older single-site version of this
# script carries only the cold-start marker; the second-instance site is then
# still patched below (partial application converges, never layers).
LINUX_MARKER="WISPR_LINUX_DEEPLINK"
SI_MARKER="WISPR_LINUX_DEEPLINK_SI"
if grep -q "$LINUX_MARKER" "$BUNDLE" && grep -q "$SI_MARKER" "$BUNDLE"; then
	echo "Already patched ($LINUX_MARKER + $SI_MARKER present in $BUNDLE)" \
		"- nothing to do."
	exit 0
fi

# --- Backup -------------------------------------------------------------------
if [[ ! -f "$BUNDLE.orig" ]]; then
	cp -p "$BUNDLE" "$BUNDLE.orig"
	echo "Backup written: $BUNDLE.orig"
fi

# --- Patch (win32 flag accessors DERIVED per site, not hardcoded) --------------
python3 - "$BUNDLE" "$LINUX_MARKER" "$SI_MARKER" <<'PY'
import sys, io, re
path, cold_marker, si_marker = sys.argv[1], sys.argv[2], sys.argv[3]
with io.open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
    data = f.read()

# Site 1 -- COLD START: the win32 guard immediately followed by the argv scan
# for the wispr-flow: URL. `process.argv.find` is unique in the bundle and can
# never collide with the second-instance handler (which scans the forwarded
# argv array, not process.argv).
#
#   if(<winflag>){const <v>=<B>(process.argv.find(<a>=>
#       <a>.startsWith("wispr-flow:")
cold_anchor = re.compile(
    r'if\((?P<flag>[\w$]+(?:\.[\w$]+)?)\)\{'        # if(<winflag>){
    r'const\s+[\w$]+='                              #   const <v>=
    r'[\w$]+\('                                     #   <B>(
    r'process\.argv\.find\('                        #   process.argv.find(
    r'(?P<a>[\w$]+)=>'                              #     <a>=>
    r'(?P=a)\.startsWith\("wispr-flow:"\)'          #     <a>.startsWith("wispr-flow:")
)

# Site 2 -- SECOND INSTANCE: the handler's argv scan, pinned by the developer
# template literal logged for Squirrel launches right before it. The forwarded
# argv array's minified name churns, so it is matched as <argv> and never
# hardcoded.
#
#   `Ignoring second-instance from Squirrel event: ${<i>}`);
#   else{if(<winflag>){const <v>=<B>(<argv>.find(<a>=>
#       <a>.startsWith("wispr-flow:")
si_anchor = re.compile(
    r'Ignoring second-instance from Squirrel event: '
    r'\$\{[\w$]+\}`\);'                             # ${<i>}`);
    r'else\{if\((?P<flag>[\w$]+(?:\.[\w$]+)?)\)\{'  # else{if(<winflag>){
    r'const\s+[\w$]+='                              #   const <v>=
    r'[\w$]+\('                                     #   <B>(
    r'(?P<argv>[\w$]+)\.find\('                     #   <argv>.find(
    r'(?P<a>[\w$]+)=>'                              #     <a>=>
    r'(?P=a)\.startsWith\("wispr-flow:"\)'          #     <a>.startsWith("wispr-flow:")
)

# Validate BOTH sites before writing anything: a changed bundle layout fails
# loudly here, never as a half-patched asar.
sites = []
for name, marker, anchor in (
    ("cold-start", cold_marker, cold_anchor),
    ("second-instance", si_marker, si_anchor),
):
    if marker in data:
        print(f"{name}: already patched ({marker} present) - skipping site.")
        continue
    matches = list(anchor.finditer(data))
    if len(matches) != 1:
        sys.exit(
            f"ERROR: expected exactly 1 {name} argv deep-link guard, "
            f"found {len(matches)}. The bundle layout may have changed; "
            f"inspect manually around the {name} argv scan."
        )
    sites.append((name, marker, anchor))

# Widen each validated guard: insert the linux clause and the marker right
# after the `{` that opens the win32-gated block. Built with concatenation so
# no `$N`/`$&` sequence can be eaten by a replacement DSL.
def widen(marker):
    def sub(m):
        head = m.group(0)
        fe = m.end('flag') - m.start()   # offset just past <winflag>
        # head[fe:fe+2] == '){' -- rewrite the guard, keep the rest
        return (
            head[:fe]
            + '||"linux"===process.platform)'
            '{/*' + marker + '*/'
            + head[fe + 2:]
        )
    return sub

for name, marker, anchor in sites:
    data, n = anchor.subn(widen(marker), data, count=1)
    if n != 1:
        sys.exit(f"ERROR: {name} substitution applied {n} times (expected 1).")
    print(f"Patched: {name} argv guard widened to include linux (1 site, "
          f"marker {marker}).")

with io.open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write(data)
PY

# --- Verify the result --------------------------------------------------------
restore() {
	echo "       Restoring backup." >&2
	cp -p "$BUNDLE.orig" "$BUNDLE"
	exit 1
}

for marker in "$LINUX_MARKER" "$SI_MARKER"; do
	if ! grep -q "$marker" "$BUNDLE"; then
		echo "ERROR: post-patch verification failed ($marker not found)." >&2
		restore
	fi
done

# Each widened guard must sit immediately before its argv scan (proves we hit
# the right sites, not some unrelated marker placement).
if ! grep -q '"linux"===process.platform){/\*'"$LINUX_MARKER"'\*/const' "$BUNDLE"; then
	echo "ERROR: $LINUX_MARKER not adjacent to the argv guard." >&2
	restore
fi
if ! grep -q '"linux"===process.platform){/\*'"$SI_MARKER"'\*/const' "$BUNDLE"; then
	echo "ERROR: $SI_MARKER not adjacent to the argv guard." >&2
	restore
fi

# Syntax-check: catch a replacement that serializes but doesn't parse before it
# ever reaches asar.
if command -v node >/dev/null; then
	if ! node --check "$BUNDLE"; then
		echo "ERROR: node --check failed on patched bundle." >&2
		restore
	fi
	echo "node --check OK"
fi

echo "OK: Linux deep-link guards widened (cold start + second instance) in $BUNDLE"
echo
echo "Patched code now does (conceptually):"
echo "  // cold start"
echo "  if (isWin32 || process.platform === 'linux') {"
echo "    const url = process.argv.find(a => a.startsWith('wispr-flow:'));"
echo "    if (url) dispatchDeepLink(url);"
echo "  }"
echo "  // already running (second-instance)"
echo "  app.on('second-instance', (e, argv) => { ..."
echo "    if (isWin32 || process.platform === 'linux') {"
echo "      const url = argv.find(a => a.startsWith('wispr-flow:'));"
echo "      if (url) return dispatchDeepLink(url);"
echo "    }"
echo "    /* no URL -> focus the Hub window as before */ ... })"
echo
echo "So a 'wispr-flow:' link now delivers on Linux whether the app is running"
echo "or not (macOS still uses open-url; Windows behavior is unchanged)."
