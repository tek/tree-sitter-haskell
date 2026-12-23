{config, util, pkgs, rust-overlay, tree-sitter, filter}: let

  version = "1.0.0";

  tools = config.outputs.packages.tools;

  tsUpstream = tree-sitter.packages.${pkgs.system}.default;

  # `tree-sitter build --wasm` expects a wasi-sdk-style directory with plain
  # tool names (`bin/clang`, ...) and hardcodes the `wasm32-unknown-wasi`
  # target triple. nixpkgs' wasi32 cross cc-wrapper only provides
  # triple-prefixed names for the newer `wasm32-unknown-wasip1` target, and
  # refuses to compile for a different target through the wrapper. We symlink
  # the plain tool names into the expected layout, and additionally wrap
  # `clang`/`clang++` to rewrite the target triple so the wrapper accepts it. The wrappers also put the directory on
  # PATH for the real clang, which looks up `wasm-ld` there; it is deliberately not on the global PATH, where its
  # `cc`/`c++` would shadow the native compilers (e.g. in node-gyp).
  wasiSdk = pkgs.runCommand "wasi-sdk" {} ''
    mkdir -p $out/bin
    cc=${pkgs.pkgsCross.wasi32.stdenv.cc}
    for f in "$cc"/bin/wasm32-unknown-wasip1-*; do
      ln -s "$f" "$out/bin/$(basename "$f" | sed 's/^wasm32-unknown-wasip1-//')"
    done
    # clang invokes the linker under the bare name "wasm-ld", which isn't
    # among the cc-wrapper's own triple-prefixed names (its "ld.lld" alias
    # dispatches to the generic ELF lld personality by basename). Use the
    # real wasm-ld binary from the unwrapped bintools package instead.
    ln -s "${pkgs.pkgsCross.wasi32.stdenv.cc.bintools.bintools}/bin/wasm32-unknown-wasip1-wasm-ld" "$out/bin/wasm-ld"

    for tool in clang clang++; do
      rm -f "$out/bin/$tool"
      ln -s "$cc/bin/wasm32-unknown-wasip1-$tool" "$out/bin/$tool.real"
      cat > "$out/bin/$tool" <<WRAP
#!${pkgs.bash}/bin/bash
dir=\$(dirname "\$0")
name=\$(basename "\$0")
export PATH="\$dir:\$PATH"
for a in "\$@"; do
  shift
  a=\$(printf '%s' "\$a" | sed -E 's/wasm32-(unknown-)?wasi(p1)?\$/wasm32-unknown-wasip1/')
  set -- "\$@" "\$a"
done
exec "\$dir/\$name.real" "\$@"
WRAP
      chmod +x "$out/bin/$tool"
    done
  '';

  console = ''
  message_part() {
    echo -en "\e[35m>>>\e[m $*"
  }
  message() {
    message_part "$*\n"
  }
  '';

  scriptErr = name: text: util.hixScript name { path = [tsUpstream]; } ''
  #!${pkgs.runtimeShell}
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  mkdir -p "$TREE_SITTER_LIBDIR"
  export EM_CACHE="''${TREE_SITTER_LIBDIR}/.emscriptencache"
  ${text}
  '';

  script = name: text: scriptErr name ''
  set -e
  ${text}
  '';

  grammarSrc = filter {
    root = ../.;
    include = [
      "grammar"
      (filter.matchExt "js")
      "hsc/grammar.js"
      "tree-sitter.json"
    ];
  };

  sharedParserSrc = filter {
    root = ../.;
    include = [
      (filter.matchExt "h")
      "src/scanner.c"
      "tree-sitter.json"
    ];
  };

  dialect = {name, dir}: let

    parserGen = pkgs.stdenv.mkDerivation {

      name = "tree-sitter-${name}-parser-gen";
      inherit version;
      src = grammarSrc;
      nativeBuildInputs = [pkgs.nodejs pkgs.tree-sitter];

      buildPhase = ''
      runHook preBuild
      cd ${dir}
      tree-sitter generate
      runHook postBuild
      '';

      installPhase = ''
      runHook preInstall
      install -Dt $out/src src/parser.c src/grammar.json src/node-types.json
      runHook postInstall
      '';

    };

    libSrc = filter {
      root = ../${dir};
      include = [
        "src"
      ];
    };

    # The dialect lives in `${dir}`, below the shared files. Dialect scanners may include the shared scanner through a
    # relative path, so the layout mirrors the repository instead of merging the dialect into the shared `src`.
    parserSrc = pkgs.runCommand "tree-sitter-${name}-parser-source" {} ''
    mkdir -p $out/${dir}
    cp -r --no-preserve=mode ${sharedParserSrc}/. $out/
    cp -r --no-preserve=mode ${libSrc}/. $out/${dir}/
    cp --no-preserve=mode ${parserGen}/src/* $out/${dir}/src/
    '';

    parserLib = pkgs.stdenv.mkDerivation {
      name = "tree-sitter-${name}-parser-lib";
      inherit version;
      src = parserSrc;
      stripDebugList = ["${name}.so"];

      buildPhase = ''
      runHook preBuild
      cd ${dir}
      $CC -fPIC -shared -Isrc -O2 -o ${name}.so src/parser.c src/scanner.c
      runHook postBuild
      '';

      installPhase = ''
      runHook preInstall
      install -Dt $out/lib ${name}.so
      runHook postInstall
      '';

    };

    parserWasm = pkgs.stdenv.mkDerivation {
      name = "tree-sitter-${name}-parser-wasm";
      inherit version;
      src = parserSrc;
      nativeBuildInputs = [pkgs.tree-sitter wasiSdk];
      env.TREE_SITTER_WASI_SDK_PATH = "${wasiSdk}";

      buildPhase = ''
      runHook preBuild
      cd ${dir}
      tree-sitter build --wasm
      runHook postBuild
      '';

      installPhase = ''
      runHook preInstall
      mkdir -p $out/
      cp tree-sitter-${name}.wasm $out/
      runHook postInstall
      '';
    };

    package = pkgs.symlinkJoin {
      name = "tree-sitter-${name}";
      paths = [parserLib parserWasm];
    };

  in {
    inherit
    grammarSrc
    parserGen
    libSrc
    parserSrc
    parserLib
    parserWasm
    package
    ;
  };

  dialect-haskell = dialect { name = "haskell"; dir = "."; };
  dialect-hsc = dialect { name = "hsc"; dir = "hsc"; };

  tree-sitter-haskell = dialect-haskell.package;
  tree-sitter-hsc = dialect-hsc.package;

  rustSrc = filter {
    root = ../.;
    include = [
      "Cargo.toml"
      "Cargo.lock"
      "test/rust"
      "bindings"
      "package.json"
      "package-lock.json"
      "queries"
    ];
  };

  rustPkgs = rust-overlay.inputs.nixpkgs.legacyPackages.${pkgs.system};

  rust = rustPkgs.rustPlatform.buildRustPackage {
    pname = "tree-sitter-haskell";
    inherit version;
    src = pkgs.symlinkJoin { name = "rust-source"; paths = [dialect-haskell.parserSrc rustSrc]; };

    cargoLock.lockFile = ../Cargo.lock;

    nativeBuildInputs = [pkgs.nodejs pkgs.tree-sitter];
  };

  bitmap-test = pkgs.stdenv.mkDerivation {
    name = "bitmap-test";
    src = ../tools/UnicodeData.txt;
    dontUnpack = true;
    doCheck = true;
    nativeBuildInputs = [tools];

    buildPhase = ''
    runHook preBuild
    mkdir $out
    tools bitmap-test --unicode-data=$src --file=$out/bitmap-test.c --gap-size=10000
    runHook postBuild
    '';

    checkPhase = ''
    runHook preCheck
    gcc -o ./test-bitmap $out/bitmap-test.c
    ./test-bitmap
    runHook postCheck
    '';

  };

  setup = ''
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  mkdir -p "$TREE_SITTER_LIBDIR"
  export EM_CACHE="''${TREE_SITTER_LIBDIR}/.emscriptencache"
  export TREE_SITTER_WASI_SDK_PATH="${wasiSdk}"
  '';

  initConfig = ''
  if [[ ! -f ''${XDG_CONFIG_HOME}/tree-sitter/config.json ]]
  then
    tree-sitter init-config
  fi
  '';

  shell = pkgs.mkShell {
    name = "tree-sitter-haskell";
    packages = [
      tsUpstream
      wasiSdk
      pkgs.nodejs
      pkgs.emscripten
      pkgs.python3
      pkgs.rustc
      pkgs.cargo
      pkgs.bc
      pkgs.gnumake
      pkgs.gcc
      pkgs.gdb
      pkgs.graphviz
    ];
    shellHook = setup;
  };

  gen-bitmaps = script "gen-bitmaps" ''
  gap_size=''${1-10000}
  ${tools}/bin/tools bitmaps --preset=id --preset=varid-start --preset=conid-start --preset=symop --preset=space \
    --file=$PWD/src/unicode.h --gap-size=$gap_size
  '';

  collectFiles = script "collect-files" ''
  known="test/known-failures/''${1##*/}.txt"
  if [[ -e $known ]]
  then
    ${pkgs.coreutils-full}/bin/comm -13 <(sort $known) <(find test/libs/$1 -name '*.hs' | sort)
  else
    find test/libs/$1 -name '*.hs' | sort
  fi
  '';

  collectFilesBench = script "collect-files-bench" ''
  ${collectFiles} $1 > $2
  '';

  parseFiles = script "parse-files" ''
  tree-sitter parse -q $(< $1)
  '';

  compileQuiet = script "tree-sitter-haskell-compile-quiet" ''
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  ${../test/ensure-parser.bash}
  '';

  resolveLib = ''
  ghc_lib="tsh-test-ghc/libraries/$lib"
  if [[ $lib == compiler ]]
  then
    lib="tsh-test-ghc/compiler"
  elif [[ -d "test/libs/$ghc_lib" ]]
  then
    lib=$ghc_lib
  fi
  '';

  benchWith = {warmup ? 3, max ? null}: libs: let
    extra = if max == null then "" else "--max-runs ${toString max}";
  in script "bench" ''
  files=$(mktemp --tmpdir)
  trap "rm -f $files" EXIT
  ${compileQuiet}
  for lib in ${libs}
  do
    ${resolveLib}
    ${pkgs.hyperfine}/bin/hyperfine \
      --warmup ${toString warmup} \
      --command-name "$lib" \
      --min-runs ''${1-10} \
      --setup "${collectFilesBench} $lib $files" \
      ${extra} \
      "${parseFiles} $files"
  done
  '';

  bench = benchWith {};

  bench-libs = script "bench-libs" ''
  export test_libs=$@
  ${bench "$test_libs"} 10
  '';

  askBenchHistory = ''
  message 'This will stash uncommitted changes to benchmark a range of commits and clean/hard-reset after each step.'
  message_part 'Continue? [yN] '
  decision=""
  read -n1 decision
  if [[ -n $decision ]]
  then
    echo ""
  fi
  if [[ $decision != 'y' ]]
  then
    exit 1
  fi
  '';

  bench-history = scriptErr "bench-history" ''
  ${console}
  if [[ $1 == '--force' ]]
  then
    shift
  else
    ${askBenchHistory}
  fi
  if ! git diff --quiet
  then
    dirty='true'
    git stash push -u
  fi
  prev=$(git name-rev --name-only HEAD)
  restore() {
    git checkout -f $prev
    if [[ -n $dirty ]]
    then
      git stash pop
    fi

  }
  trap 'restore' EXIT
  trap 'restore' INT
  range="''${1:-$prev~10..$prev}"
  message "Benchmarking range '$range'"
  for rev in $(git rev-list $range)
  do
    git checkout $rev
    tree-sitter generate --build
    eval ${benchWith {warmup = 0;} "\${bench_history_libs:-haskell-language-server}"} ''${bench_history_runs:-5}
    git clean -fd
    git reset --hard
  done
  '';

  unit-tests = script "tree-sitter-haskell-unit-tests" ''
  tree-sitter test
  test/parse/run.bash
  test/query/run.bash
  test/tags-local/run.bash
  '';

  tests = script "tree-sitter-haskell-tests" ''
  ${unit-tests}
  test/parse-libs native
  test/parse-libs wasm
  cargo test
  '';

  ciApp = pkgs.writeShellApplication {
    name = "tree-sitter-haskell-ci";
    runtimeInputs = [
      tsUpstream
      pkgs.nodejs
      pkgs.emscripten
      pkgs.python3
      pkgs.rustc
      pkgs.cargo
      pkgs.bc
      pkgs.gnumake
      pkgs.gcc
    ];
    text = ''
    ${setup}
    ${initConfig}
    npm install
    ${tests}
    '';
  };

  ci = "${ciApp}/bin/tree-sitter-haskell-ci";

  time = "${pkgs.time}/bin/time";

  report-mem = let
    parseQuiet = script "parse-hls-quiet" ''
    tree-sitter parse -q "$@" >/dev/null
    '';
  in script "tree-sitter-haskell-report-mem" ''
  set -Eo pipefail
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  ${compileQuiet}
  files=$(${collectFiles} tsh-test-ghc/compiler)
  echo -en '\e[35m>>>\e[m \e[34mMemory\e[m: '
  ${time} -f '%Mk rss | %c invol | %w vol' ${parseQuiet} $=files
  '';

  report-quick = script "tree-sitter-haskell-report-quick" ''
  set -o pipefail
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  echo -en '\e[35m>>>\e[m \e[34mCompile\e[m: '
  ${time} -f '%es (%c, %w)' ${compileQuiet}
  echo -e "\e[35m>>>\e[m \e[34mFile size\e[m: $(stat -c %s $TREE_SITTER_LIBDIR/haskell.so)"
  ${unit-tests} >/dev/null || (echo -e '\e[35m>>>\e[m \e[31mTests failed!\e[m' && false)
  ${report-mem}
  '';

  report-size = script "tree-sitter-haskell-report-size" ''
  set -o pipefail
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  echo -en '\e[35m>>>\e[m \e[34mGenerate\e[m: '
  ${time} -f '%es (%c, %w)' tree-sitter generate
  ${report-quick}
  '';

  report = script "tree-sitter-haskell-report" ''
  set -o pipefail
  export TREE_SITTER_LIBDIR="$PWD/.lib"
  ${report-size}
  test/parse-libs
  ${bench "postgrest haskell-language-server semantic"}
  '';

  gen-parsers = script "tree-sitter-haskell-gen-parsers" ''
  cp ${dialect-haskell.parserGen}/src/* src/
  cp ${dialect-hsc.parserGen}/src/* hsc/src/
  '';

  releaseSrc = filter {
    root = ../.;
    exclude = [
      ".github"
      "nix"
      "test"
      "tools"
      ".gitignore"
      "flake.nix"
      "flake.lock"
      "cabal.project"
    ];
  };

  # Tracked sources without development-only files, overlaid with the generated parsers of both dialects.
  release-tarball = let
    name = "tree-sitter-haskell-${version}";
  in pkgs.runCommand "${name}-tarball" {} ''
  mkdir ${name}
  cp -r --no-preserve=mode ${releaseSrc}/. ${name}/
  cp ${dialect-haskell.parserGen}/src/* ${name}/src/
  cp ${dialect-hsc.parserGen}/src/* ${name}/hsc/src/
  mkdir -p $out
  tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -czf $out/${name}.tar.gz ${name}
  '';

  tests-gen = script "tree-sitter-haskell-tests-gen" ''
  tree-sitter generate
  ${tests}
  '';

in {
  inherit
    dialect-haskell
    dialect-hsc
    bitmap-test
    shell
    gen-bitmaps
    tree-sitter-haskell
    bench
    bench-libs
    bench-history
    benchWith
    unit-tests
    tests
    tests-gen
    ci
    rust
    report
    report-mem
    report-size
    report-quick
    gen-parsers
    release-tarball
    ;
}
