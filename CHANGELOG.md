# Changelog

Until 1.0 the language edition is the minor version. Each release lists the language,
the emitters and the API separately.

## 0.1.0 (unreleased)

The language was called Glint until this release; it is BULG, the Backend-Unified
Language for Graphics, and its files are `.bulg`.

### Language
- Tokens: names, keywords (BULG's `import alias uniform block param spec extern program
  template link`, GLSL's statements and qualifiers), integer literals (decimal, hex, `u`),
  float literals (`1.`, `.5`, `1e3`, `f`), strings (one line, no escapes), every GLSL
  operator. `while`, `do`, `switch` and `precision` are keywords so that their use gets a
  diagnostic of its own.
- No preprocessor: `#define` and the like give E0001 with a hint.
- Grammar: `import "path" [: names];`, `alias NAME = expr;`, `uniform block NAME { ... };`,
  `struct`, declarations with `const uniform in out flat param spec` and
  `layout(location = n)`, several names per declaration, arrays (`vec4 a[8]`, `float[9]`),
  `{ key(args), key }` metadata, functions, prototypes, `extern` prototypes, and
  `program [template] NAME [: PARENT] { vertex "f"; fragment "f"; link "f"; spec N = e; }`.
- Statements: blocks, declarations, expressions, `if`/`else`, `for`, `return`, `break`,
  `continue`, `discard`. `while`, `do`, `switch` (E0101) and `precision` (E0102) are named.
- Expressions: GLSL's operators and precedence, `?:`, assignment operators, calls and
  constructors (`float[9](...)`), indexing, fields and swizzles, `++`/`--`. No comma
  operator.
- BULG's own keywords cannot be names; using one as a name says so.
- Checking, as `docs/language.md` specifies it:
  - types: scalars, `half`, vectors, square matrices, `sampler2D`, structs, arrays;
  - GLSL ES 3.00's operators, without implicit conversions;
  - constructors, swizzles, indices with constant bounds, `length()`;
  - the built-in functions of chapter 8 and the `gl_` variables;
  - overloads, `out`/`inout` arguments that must be writable;
  - constant expressions, with values computed for sizes, locations and spec values;
  - scopes, free declaration order, imports with name lists, aliases;
  - uniform blocks with std140 offsets and defaults, `param`/`spec` metadata (with bare
    words: `curve(exp)`);
  - no recursion.
- Programs: templates and parents, stages linked from their modules, `extern`s filled by
  exactly one definition, spec values, what each stage may use.
- Metadata: the core keys (`range`, `step`, `label`, `group`, `unit`, `color`, `tiers`)
  are checked: their arguments, the declarations they are for, a default or tier outside
  its `range`, a key given twice (E0230). A host's schema of its own keys
  (`MetaSchema`, ZON) makes an unknown key an error (E0231, with the nearest key as a
  hint) and has its keys' arguments checked.

### API
- `parse` (with `Parser`): a whole tree even when there are errors; recovery at the end of
  the statement or item. Nesting bounded by `Limits.nesting` (E0103).
- `Ast`: a flat node array, lists in `extra`, every node tied to a token, literals as
  written. `Ast.print` writes canonical text that parses back to the same text and the
  same tree; `printWith(.{ .all_parens = true })` prints the tree's shape.
- Diagnostic codes E0100-E0107 for parsing, E0200-E0231 for checking and linking.
- `Session`: sources in, then `analyze`; `modules` (the typed IR, `Ir.Module`) and
  `programs` (`Ir.Program`: per stage, the modules, `main`, the extern fills, the reachable
  functions, what the stage uses). Everything in the session's arena.
- `types` (the built-in types at fixed indices, interned structs and arrays, std140) and
  `builtins` (every overload, expanded at compile time).
- The `bulg` command: `parse`, `check`, `emit`, `gen`, `reflect` and `print [--shape]`.
- `Session.Options.meta_schema`; `MetaSchema.parse` (ZON) and `MetaSchema.problem`;
  `meta.core`, the core keys as a schema.
- `edit.setDefault`: a param's default rewritten in its source text, everything else
  kept; `bulg set-default` (one value, or `--from` a file of them) checks the tree with
  the new values before it writes. `bulg check` and `gen` take `--meta-schema`.
- `Session.stageChecked`, `programChecked`; `Diagnostic.List.errorsIn` (per source, dropped
  ones included).
- `Source` (line and column of a span), `Diagnostic` (stable codes E0001-E0007, a list with
  a limit, rendering with a caret), `Limits`, `Token`, `Lexer.tokenize`.
- `cost`: what a stage costs once every call is inlined, after specialisation: its size,
  its size with every loop of a constant count unrolled (an upper bound: a compiler
  unrolls only short loops), the work
  and texture reads of one invocation. `bulg stats` prints a tree's, writes them as JSON
  (bulg.stats/1) and compares a run with a baseline; `zig build check` holds the golden
  tree's.

### Reflection and the build
- `reflect.reflect`: per program, what its texts declare:
  - blocks with std140 offsets and defaults;
  - loose uniforms, and samplers with their slots;
  - params and spec constants, with values and metadata;
  - inputs, varyings and outputs;
  - what each stage uses, and the source files.
- `zig_gen.generate`: a shader tree as one Zig source. It has the texts, the reflection
  as tables, and an `extern struct` per block, checked at compile time. It imports only
  `std`.
- `reflection_json.write`: the same as JSON, `bulg.reflection/1`.
- `addShaderTree` (build.zig): a directory of `.bulg` files as a Zig module, made at
  build time; `.meta_schema` names the host's metadata keys. Each param in the reflection
  names the module that declares it. `examples/hello` uses it, and the check builds and tests it.
- A fixed-buffer test: the golden world tree is checked, emitted and reflected in
  1 MiB, using about 350 KiB.

### Emitters
- GLSL ES 3.00 and GLSL 3.30 (`glsl.emit`), as `docs/targets.md` specifies:
  - complete texts, with spec constants specialised and `if (SPEC)` folded;
  - only what `main` reaches, in the sources' order;
  - literals as written, minimal parentheses;
  - clashing names renamed;
  - a line map, and `mapLog` for drivers' logs.
- MSL (`emit` with `.msl`, `metalStage` for what a host binds), as `docs/targets.md`
  specifies. Entry points are named for what their text is made of, so that a whole tree
  links into one library: `<module>_vert`/`_frag` for a stage its programs give nothing
  they can change (one function, compiled once), `<module>_vert_<hash>` for one they do,
  the hash of its inputs (`reach.Inputs`: the spec values it reads, the loose uniforms,
  the externs' fills), so that programs giving equal inputs share it too (`entryName`;
  `entry` and `msl_entry` in the generated Zig). `bulg emit --dialect msl` writes each
  function once. `bulg gen` refuses one name with two texts. `tests/metal_compile.sh`
  links the golden texts into one library.
- A program's `target FORMAT [depth] [blend MODE];` items say what it draws into; a
  child has its parent's, then its own. The names are the host's, checked against a
  schema's `.formats` and `.blends` when it lists them (E0232, with the nearest name as
  the hint). They are in `Ir.Program.targets`, the generated `Info.targets`, the JSON
  reflection and the manifest's `programs[].targets`.
- `bulg emit --root DIR` names modules by their path in the tree (as `gen` does), and an
  unknown import under named files says so; `--manifest FILE` writes the emitted files,
  their entry points and each program's stages as JSON (`bulg.manifest/1`,
  `manifest.make`), and `--meta-schema` is taken as by `gen`. `bulg --help`,
  `bulg help COMMAND` and `bulg COMMAND --help` say what each command takes. The command
  writes its output streaming (a positional writer wrote over a redirected log).
- Golden texts (`tests/golden`, `zig build update-golden`), and each directory's MSL entry
  points' names (`expected/entries.txt`) and manifest (`expected/manifest.msl.json`),
  one text a name. `tests/golden/tree` is shaped
  like a host's tree (one stage most programs share, each way a program changes a stage);
  `tests/metal_tree.sh`, in the macOS job, emits it as `bulg emit` writes it and links the
  directory, as it is, into one library for macOS and iOS.
- `zig build check-gpu` links the golden ES 3.00 texts in Chromium's WebGL 2.
