{
  "targets": [
    {
      "target_name": "tree_sitter_agentica_binding",
      "sources": [
        "binding.cc",
        "parser.c",
        "scanner.c"
      ],
      "include_dirs": [
        "<!@(node -p \"require('node-addon-api').include\")",
        "node_modules/tree-sitter/vendor/tree-sitter/lib/include",
        "."
      ],
      "defines": ["NODE_ADDON_API_DISABLE_CPP_EXCEPTIONS", "NAPI_VERSION=8"],
      "cflags": ["-O2"],
      "cflags_cc": ["-O2"]
    }
  ]
}
