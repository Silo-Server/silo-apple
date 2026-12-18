# Silo Sync cryptography for Apple

The Apple clients build the portable C implementations of ML-DSA-44 and
ML-KEM-768 from [PQ Code Package](https://github.com/pq-code-package).
Each library builds as one translation unit. The two wrappers keep internal
symbols private and clear expanded secret keys before returning to Swift.
The application supplies fresh randomness from Security.framework, checks
input lengths, and handles authenticated encryption with CryptoKit.

The exact upstream revisions and license appear in
[Third-Party Notices](../../THIRD_PARTY_NOTICES.md). Each file under
`Sources/Vendor` retains its original upstream path and contents. To verify a
file against a checkout of the pinned revision, run this from that directory.

```sh
git -C "$MLDSA_NATIVE" show HEAD:mldsa/src/sign.c | cmp - mldsa/src/sign.c
git -C "$MLKEM_NATIVE" show HEAD:mlkem/src/kem.c | cmp - mlkem/src/kem.c
```

For updates, use Clang's dependency listing (`clang -MM`) on the two
wrappers with the include paths in `Package.swift` and the full upstream
directories. Copy the portable dependencies and both public headers without
modifying them. Update the source references and license notice, then run
the Sync tests against the published vectors on each supported Apple SDK.
