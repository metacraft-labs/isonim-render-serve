## Per-test config for ``test_webp_ffi_absent_library.nim``. Nim reads
## ``<project>.nims`` beside the main module after the repo-root
## ``config.nims``.
##
## Points the libwebp binding at a file that cannot exist, so this test
## binary runs exactly as it would on a host without libwebp, whatever the
## host really has. ``isonimLibwebpPath``, when set, is the ONLY candidate
## ``webp_libwebp_ffi`` tries: no pkg-config path, no bare soname, no
## system path. The directory is inside the checkout and is never created.
switch("define",
  "isonimLibwebpPath=" & thisDir() & "/no-such-libwebp/libwebp-absent.so")
