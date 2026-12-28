## Justfile - isonim-render-serve.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

# `{{rq}}`: the RunQuota bridge (see runquota.just). Every heavy command in a
# recipe that does not go through `repro` is prefixed with it, so it takes a
# lease from the host's shared budget; it is empty where RunQuota is absent.
import 'runquota.just'

alias t := test
alias fmt := format

src-paths := "--path:src --path:tests"
nim-flags := "--styleCheck:usages --styleCheck:error"

# Every suite the direct recipes (`_matrix`, `lint-nim`) compile and run.
# `repro.nim`'s `justfileMatrixSuites` must name the same suites: `just test`
# runs each of them at the release and the debug point through the graph,
# as the former `test-orc` recipe did, and a suite missing there loses its
# debug run. Keep this list, `justfileMatrixSuites` and `tests/` in step.
tests := "tests/test_packet_codec_roundtrip.nim tests/test_ws_frame_codec.nim tests/test_ws_test_client_keeps_early_bytes.nim tests/test_bridge_hello_first.nim tests/test_bridge_stub_frame_source.nim tests/test_bridge_input_roundtrip.nim tests/test_protocol_violation_close.nim tests/test_bridge_frame_bounds.nim tests/test_serve_binds_loopback_by_default.nim tests/test_listen_failure_frees_socket.nim tests/test_serve_requires_launch_token.nim tests/test_serve_option_values.nim tests/test_gpui_adapter_renderframe.nim tests/test_gpui_adapter_streams_task_app.nim tests/test_gpui_input_routes_to_fireevent.nim tests/test_diff_region_encoder.nim tests/test_bridge_diff_streaming.nim tests/test_browser_diff_decoder.nim tests/test_freya_adapter_renderframe.nim tests/test_freya_adapter_streams_task_app.nim tests/test_freya_input_routes_to_fireevent.nim tests/test_freya_render_budget.nim tests/test_cocoa_adapter_compile.nim tests/test_cocoa_adapter_macos_only.nim tests/test_cocoa_adapter_list_rows_macos_only.nim tests/test_cocoa_adapter_unsettled_macos_only.nim tests/test_bridge_frame_not_ready.nim tests/test_android_adapter_compile.nim tests/test_nimcache_is_worktree_local.nim tests/test_webp_ffi_absent_library.nim tests/test_no_legacy_isonim_apis.nim"

# Build through the Reprobuild graph (`repro.nim`), which leases every action
# from the host's RunQuota budget: the server (`test-logs/isonim_render_serve`)
# and every suite in both profiles `just test` runs. CI runs the same command.
# The GPUI and Freya suites need the renderer shims built first (see `_matrix`).
build:
    repro build

# Run every suite through the Reprobuild graph (`repro test`): each suite in
# `tests` at `--mm:orc --threads:on` with `-d:release` and with `-d:debug`, the
# two points the former `test-orc` recipe ran, plus the suites only the graph
# runs, at the release point. The style gate (`--styleCheck:usages
# --styleCheck:error`) comes from `config.nims`. CI runs the same command.
# The GPUI and Freya suites need the renderer shims built first (see `_matrix`).
test:
    repro test

test-unit:
    @mkdir -p test-logs
    @for t in tests/test_packet_codec_roundtrip.nim tests/test_ws_frame_codec.nim tests/test_diff_region_encoder.nim tests/test_browser_diff_decoder.nim; do \
      echo "[unit] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
          -r $t 2>&1 | tee -a test-logs/test-unit.log; \
    done

# The integration tests load the GPUI and Freya renderer shims; see
# `_matrix` for how each shim is found.
test-integration:
    ../isonim-freya/tools/with_shim_path.sh just _test-integration

_test-integration:
    @mkdir -p test-logs
    @for t in tests/test_bridge_hello_first.nim tests/test_bridge_stub_frame_source.nim tests/test_bridge_input_roundtrip.nim tests/test_protocol_violation_close.nim tests/test_bridge_frame_bounds.nim tests/test_serve_binds_loopback_by_default.nim tests/test_listen_failure_frees_socket.nim tests/test_serve_requires_launch_token.nim tests/test_serve_option_values.nim tests/test_gpui_adapter_renderframe.nim tests/test_gpui_adapter_streams_task_app.nim tests/test_gpui_input_routes_to_fireevent.nim tests/test_bridge_diff_streaming.nim tests/test_freya_adapter_renderframe.nim tests/test_freya_adapter_streams_task_app.nim tests/test_freya_input_routes_to_fireevent.nim; do \
      echo "[integration] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
          -r $t 2>&1 | tee -a test-logs/test-integration.log; \
    done

# The orc release and debug points, compiled and run directly (no graph).
# `just test` runs the same two points through `repro test`.
test-orc:
    just _matrix orc release on
    just _matrix orc debug on

# Every suite in `tests` at the release and debug points, run directly with the
# compiler in the dev shell (no `repro` needed): the matrix the former
# `just test` ran. CI's nix-flavour `test` job runs it; each compile and run
# takes a RunQuota lease through `_matrix-run`'s `{{rq}}`.
test-matrix: test-orc

test-arc:
    just _matrix arc release on

test-refc:
    just _matrix refc release on

test-threads-off:
    just _matrix orc release off

test-all: test-orc test-arc test-refc test-threads-off

# The tests load two Rust cdylibs that this repository does not build: the
# GPUI shim (isonim-gpui) and the Freya shim (isonim-freya). Build each with
# its owner's recipe first: `just rust-build` in ../isonim-gpui and in
# ../isonim-freya. Each shim is then found the way its owner provides:
#
# * Freya: `isonim_freya/bindings` loads `libfreya_nim_shim` by bare soname.
#   `../isonim-freya/tools/with_shim_path.sh` asks cargo where it built it
#   (honouring CARGO_TARGET_DIR) and puts that directory on the loader path.
#   It needs `cargo` on PATH, which the dev shell provides.
# * GPUI: `isonim_gpui/bindings` bakes the absolute path of
#   ../isonim-gpui/rust/target/debug/libgpui_nim_shim.so into the binary when
#   that file exists at compile time, and falls back to the bare soname. With
#   CARGO_TARGET_DIR set the fallback applies, and the soname resolves only
#   because the loader path above also holds the GPUI shim when both siblings
#   share one absolute CARGO_TARGET_DIR. isonim-gpui has no locator of its own
#   yet.
_matrix mm mode threads:
    ../isonim-freya/tools/with_shim_path.sh just _matrix-run {{mm}} {{mode}} {{threads}}

_matrix-run mm mode threads:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

lint: lint-nim lint-nix lint-markdown

lint-nim:
    @mkdir -p test-logs
    {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc src/isonim_render_serve.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

# Lint every tracked Markdown document. A finding fails the recipe, and so does
# a missing markdownlint-cli2 (the dev shell provides it): a lint that cannot
# run must not report success.
lint-markdown:
    #!/usr/bin/env bash
    set -euo pipefail
    command -v markdownlint-cli2 >/dev/null
    inventory=$(mktemp)
    trap 'rm -f "$inventory"' EXIT
    git ls-files -z -- '*.md' > "$inventory"
    documents=()
    while IFS= read -r -d '' document; do
      documents+=("$document")
    done < "$inventory"
    if (( ${#documents[@]} == 0 )); then
      echo "No tracked Markdown documents" >&2
      exit 1
    fi
    markdownlint-cli2 "${documents[@]}"

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/isonim_render_serve.nim src/isonim_render_serve/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' isonim_render_serve.nimble

bench *FLAGS:
    @echo "isonim-render-serve has no benchmark suite yet — frame throughput will land in a follow-up milestone."

bench-quick:
    just bench --quick

clean:
    rm -rf test-logs nim-cache

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh

# The gate for the `{{rq}}` bridge: every bridged recipe above takes a lease
# for each heavy command, and two sessions at once stay inside one budget
# (`tests/test_runquota_bridge.sh`, with a stand-in compiler and a private
# RunQuota daemon); then the same run with `{{rq}}` stripped from the
# Justfile, which must fail. Needs `runquota` with the `run` verb and
# `runquotad` on PATH (or in RUNQUOTA_BIN_DIR), and `cargo` for the Freya
# shim locator `_matrix` runs.
test-runquota-bridge:
    bash tests/test_runquota_bridge.sh --require
    bash tests/test_runquota_bridge.sh --require --mutate-drop-bridge
