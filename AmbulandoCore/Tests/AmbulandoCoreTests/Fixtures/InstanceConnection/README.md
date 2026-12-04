# Independent instance-connection v1 vectors

These JSON/PNG bytes are copied unchanged from the NStack producer repository's
`tests/fixtures/instance-connection-v1/`. Its standalone `generate.ts` uses
nostr-tools and QR generation, importing no production codec. They are independent
of the Swift parser. Tests explicitly use the vectors' clock `1806667200`; live
imports and service proofs continue to use the current production clock.

The HTTPS-only fixture covers the canonical punycode origin for bücher.example.
The PNGs must decode to exactly the UTF-8 bytes of each JSON fixture's `code`.
Synthetic signing identities in these public vectors are not user credentials.
