// Node binding for the tree-sitter-agentica grammar (parser.c/scanner.c
// from agentica-lang/tree-sitter-agentica, checked out separately —
// see tools/jscpd/run.mjs). The grammar repo ships no node binding
// ("node": false in its tree-sitter.json), so this is the minimal
// addon the `tree-sitter` npm package accepts: a `language()` function
// returning the language as a type-tagged external (the tag is the
// one node-tree-sitter's UnwrapLanguage checks, language.cc).
#include <napi.h>

typedef struct TSLanguage TSLanguage;
extern "C" const TSLanguage *tree_sitter_agentica(void);

static napi_value LanguageFn(napi_env env, napi_callback_info info) {
  napi_value ext;
  const napi_type_tag tag = {0x8AF2E5212AD58ABF, 0xD5006CAD83ABBA16};
  napi_create_external(env, (void *)tree_sitter_agentica(), nullptr, nullptr, &ext);
  napi_type_tag_object(env, ext, &tag);
  return ext;
}

Napi::Object Init(Napi::Env env, Napi::Object exports) {
  napi_value fn;
  napi_create_function(env, "language", NAPI_AUTO_LENGTH, LanguageFn, nullptr, &fn);
  exports.Set("language", Napi::Value(env, fn));
  return exports;
}

NODE_API_MODULE(tree_sitter_agentica_binding, Init)
