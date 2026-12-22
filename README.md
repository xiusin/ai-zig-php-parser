# PHP 8.5 AOT Compiler in Zig

A PHP 8.5 Ahead-of-Time compiler implemented in Zig. Compiles PHP source code directly to native executables — no interpreter, no bytecode, no runtime dependency.

## Features

### Core Language Support
- ✅ Complete PHP 8.5 syntax support
- ✅ Dynamic type system with all PHP data types
- ✅ Object-oriented programming with classes, interfaces, and traits
- ✅ Advanced function features (closures, arrow functions, named parameters)
- ✅ Error handling with exceptions and try-catch-finally
- ✅ PHP 8.5 new features (pipe operator, clone with, URI extension)

### AOT Compilation
- ✅ Type Inference — static type analysis
- ✅ SSA-based IR — Static Single Assignment intermediate representation
- ✅ Optimizer — DCE, constant folding, inlining, CSE, LICM, loop unrolling
- ✅ Native Code Generation — direct compilation to machine code
- ✅ Cross-compilation — compile for any supported platform from any host
- ✅ Dead Code Elimination — only includes used runtime functions
- ✅ Debug Information — DWARF debug info for debugging compiled binaries
- ✅ Multi-file Support — handles include/require dependencies automatically
- ✅ Go-style Coroutine Runtime — built-in M:N scheduler with channels

### Standard Library (AOT-compiled)
- ✅ Array functions (array_map, array_filter, array_reduce, etc.)
- ✅ String functions (strlen, substr, str_replace, etc.)
- ✅ Math functions (abs, round, sqrt, pow, etc.)
- ✅ Date/time functions (date, time, strtotime, etc.)
- ✅ File system functions (file_get_contents, file_put_contents, etc.)
- ✅ JSON functions (json_encode, json_decode)
- ✅ Hash functions (md5, sha1, hash, etc.)

## Installation

### Prerequisites
- Zig 0.16.0
- libc (for system integration)

### Building from Source

```bash
git clone <repository-url>
cd parser
zig build
```

The compiled AOT compiler will be available at `./zig-out/bin/php-aot`.

## Usage

### Basic Compilation

```bash
# Compile PHP to native executable
./zig-out/bin/php-aot hello.php

# Compile with custom output name
./zig-out/bin/php-aot --output=myapp hello.php

# Compile with optimizations
./zig-out/bin/php-aot --optimize=release-fast --static app.php

# Compile for a specific target platform
./zig-out/bin/php-aot --target=x86_64-linux-gnu app.php

# Generate fully static executable
./zig-out/bin/php-aot --static app.php

# List all supported target platforms
./zig-out/bin/php-aot --list-targets
```

### Compiler Options

| Option | Description |
|--------|-------------|
| `--output=<file>` | Specify output file name (default: aot_compile_\<input\>) |
| `--target=<triple>` | Target platform (e.g., x86_64-linux-gnu, aarch64-macos-none) |
| `--optimize=<level>` | Optimization level: debug, release-safe, release-fast, release-small |
| `--static` | Generate fully static linked executable |
| `--no-static` | Disable static linking |
| `--no-debug-info` | Disable debug info (implies strip in non-Debug) |
| `--no-link` | Skip final link step (emits Zig code) |
| `--dump-ir` | Dump generated IR for debugging |
| `--dump-ast` | Dump parsed AST for debugging |
| `--dump-zig` | Dump generated Zig code |
| `--emit-asm[=<file>]` | Emit assembly (.s) from Zig compilation |
| `--emit-llvm-ir[=<file>]` | Emit LLVM IR (.ll) from Zig compilation |
| `--emit-llvm-bc[=<file>]` | Emit LLVM bitcode (.bc) from Zig compilation |
| `--mcpu=<cpu>` | Pass -mcpu=\<cpu\> to Zig (e.g. native) |
| `--zig-flag=<flag>` | Extra flag passed to zig build-exe (repeatable) |
| `--timing` | Print per-stage AOT compilation timings |
| `--verify-ir` | Verify IR after each optimization pass |
| `--verbose` | Verbose output during compilation |
| `--list-targets` | List all supported target platforms |
| `--help, -h` | Show help message |
| `--version, -v` | Show version information |

### Supported Target Platforms

- **Linux**: x86_64-linux-gnu, x86_64-linux-musl, aarch64-linux-gnu, arm-linux-gnueabihf
- **macOS**: x86_64-macos-none, aarch64-macos-none
- **Windows**: x86_64-windows-msvc, x86_64-windows-gnu

### AOT Compilation Pipeline

```
PHP Source → Lexer → Parser → AST → Type Inference → IR Generation →
Optimization → Native Code Generation → Linking → Native Executable
```

## Extension System

The compiler supports a powerful extension system for third-party developers.

### Loading Extensions

```bash
# Load a single extension
./zig-out/bin/php-aot --extension=./myextension.so script.php

# Load multiple extensions
./zig-out/bin/php-aot --extension=./ext1.so --extension=./ext2.so script.php
```

Or via configuration file:

```json
{
    "extensions": [
        "./extensions/mysql.so",
        "./extensions/redis.so"
    ]
}
```

### Extension Development Guide

Extensions are written in Zig and compiled as dynamic libraries. See `examples/extensions/sample_extension.zig` for a complete example.

## Configuration File

The compiler looks for configuration in this order:
1. `.zigphp.json` in the current directory
2. `zigphp.config.json` in the current directory

### Configuration Options

```json
{
    "extensions": [
        "./extensions/mysql.so",
        "./extensions/redis.so"
    ],
    "include_paths": [
        "./lib",
        "./vendor"
    ],
    "error_reporting": 32767
}
```

| Option | Type | Description |
|--------|------|-------------|
| `extensions` | array | List of extension paths to auto-load |
| `include_paths` | array | Additional paths for include/require |
| `error_reporting` | number | Error reporting level |

## Examples

### Basic PHP Script
```php
<?php
echo "Hello, World!\n";

$name = "PHP 8.5";
echo "Welcome to {$name}!\n";
?>
```

### Object-Oriented Programming
```php
<?php
class Person {
    public function __construct(
        private string $name,
        private int $age
    ) {}

    public function greet(): string {
        return "Hello, I'm {$this->name} and I'm {$this->age} years old.";
    }
}

$person = new Person("Alice", 30);
echo $person->greet();
?>
```

### Modern PHP Features
```php
<?php
// Arrow functions
$numbers = [1, 2, 3, 4, 5];
$squared = array_map(fn($x) => $x * $x, $numbers);

// Pipe operator (PHP 8.5)
$result = $numbers
    |> array_filter(fn($x) => $x % 2 === 0)
    |> array_map(fn($x) => $x * 2)
    |> array_sum;

echo "Result: {$result}\n";
?>
```

## Architecture

### Core Components

1. **Lexer** (`src/compiler/lexer.zig`) — Tokenizes PHP source code
2. **Parser** (`src/compiler/parser.zig`) — Builds Abstract Syntax Tree
3. **AOT Compiler** (`src/aot/`) — Complete compilation pipeline:
   - **Type Inference** (`src/aot/type_inference.zig`) — Static type analysis
   - **Symbol Table** (`src/aot/symbol_table.zig`) — Scope and symbol management
   - **IR Generator** (`src/aot/ir_generator.zig`) — SSA-based intermediate representation
   - **Optimizer** (`src/aot/optimizer.zig`) — DCE, constant folding, inlining
   - **Code Generator** (`src/aot/codegen.zig`) — Native machine code generation
   - **Runtime Library** (`src/aot/runtime_lib.zig`) — Native PHP runtime support
   - **Linker** (`src/aot/linker.zig`) — Static linking for multiple platforms
   - **Diagnostics** (`src/aot/diagnostics.zig`) — Error reporting and warnings

### Project Structure

```
├── src/
│   ├── compiler/          # Lexer, parser, AST
│   ├── aot/               # AOT compiler modules
│   │   ├── compiler.zig   # Main AOT compiler entry
│   │   ├── ir.zig         # Intermediate representation
│   │   ├── ir_generator.zig # IR generation from AST
│   │   ├── type_inference.zig # Static type analysis
│   │   ├── codegen.zig    # Native code generation
│   │   ├── optimizer.zig  # IR optimization passes
│   │   ├── linker.zig     # Static linking
│   │   ├── native_linker.zig # Native linker implementation
│   │   ├── runtime_lib.zig # Native runtime library
│   │   └── diagnostics.zig # Error reporting
│   ├── extension/         # Extension system
│   ├── config/            # Configuration system
│   ├── benchmark/         # Benchmark utilities
│   └── main.zig          # Entry point
├── examples/             # Example PHP scripts
├── docs/                 # Documentation
├── scripts/              # Test & utility scripts
└── build.zig            # Build configuration
```

## Testing

### Running Tests

```bash
# Run all tests
zig build test

# Run AOT compiler tests
zig build test-aot
```

## Compatibility

### PHP Version Compatibility

The compiler targets PHP 8.5 compatibility with support for:
- All PHP 8.0-8.5 language features
- Standard library functions
- Error handling semantics
- Type system behavior

### Known Limitations

- Fiber / Generator (yield/yield from) — permanently excluded (AOT native binary has no PHP execution stack)
- spl, eval, ob — excluded
- PHP interpreter-only functions (phpinfo, phpversion, etc.)

See [KNOWN_ISSUES.md](KNOWN_ISSUES.md) for detailed information.

## Development

### Contributing

1. Follow Zig coding conventions
2. Add tests for new features
3. Update documentation
4. Ensure all tests pass with `zig build test`
5. Check for memory leaks

## License

[License information to be added]
