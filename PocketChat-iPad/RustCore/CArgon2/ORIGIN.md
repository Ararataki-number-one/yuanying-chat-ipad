# Argon2 reference implementation

The Swift fallback uses the portable reference implementation from
[argon2-cffi-bindings 25.1.0](https://pypi.org/project/argon2-cffi-bindings/25.1.0/#files),
source archive argon2_cffi_bindings-25.1.0.tar.gz (SHA-256
b957f3e6ea4d55d820e40ff76f450952807013d361a65d7f28acc0acbf29229d).

Only the library files needed for ARGON2_NO_THREADS and src/ref.c
are included from extras/libargon2. Upstream code and license are
preserved apart from trailing whitespace in LICENSE and src/encoding.c. The SwiftPM module map is local. See [LICENSE](LICENSE).
