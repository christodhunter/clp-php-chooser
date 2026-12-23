# Sury archive key: provenance and verification

`src/lib/sury-key.fpr` pins the **primary-key fingerprint** of the Sury archive signing key:

    1505 8500 A023 5D97 F5D1  0063 B188 E2B6 95BD 4743
    (15058500A0235D97F5D10063B188E2B695BD4743, long id B188E2B695BD4743)
    uid  DEB.SURY.ORG Automatic Signing Key <deb@sury.org>, RSA 3072, created 2019-03-18, expires 2028-02-04
    signing subkey 45BEA3E529112086C622F8A4B214EAC28059B8AC

## How it was obtained (2026-12-21)

1. `https://packages.sury.org/php/README.txt` (Sury's setup script) and `https://deb.sury.org/` document the archive; the
   key itself is published at `https://packages.sury.org/php/apt.gpg` (fetched with `curl --proto '=https' --tlsv1.2`).
   `gpg --show-keys --with-colons` on it: exactly one certificate, fingerprint above. sha256 of the file:
   `b486fd5488185c4c46467960fa69c53d5085fec492cf76b9eaf3db33561c9d7c`.
2. Cross-checks, all giving the same primary fingerprint:
   - the key inside `https://packages.sury.org/debsuryorg-archive-keyring.deb` (`usr/share/keyrings/debsuryorg-archive-keyring.gpg`,
     `etc/apt/trusted.gpg.d/debsuryorg-archive.gpg`, `deb.sury.org-php.gpg`; the .gpg is byte-identical to `apt.gpg`);
   - the copy installed earlier by that package in the test container;
   - the Ubuntu keyserver: `https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x15058500A0235D97F5D10063B188E2B695BD4743`
     returns the same certificate (this one is served by a third party, keyed by the fingerprint).

## Honest limits

All sources except the keyserver are served by `packages.sury.org` itself, so they are **not independent of the party being
trusted**. The keyserver only confirms that a certificate with this fingerprint and uid exists in the public SKS-style
network, not that it is Sury's. Web searches for the fingerprint found no further third-party page. **Verify the fingerprint
yourself** (for example against a Debian/Ubuntu machine that already uses Sury, or by asking Sury) before relying on it.
The pin still removes the real weaknesses of the old flow: a later change of the key at the server (or a MITM) is detected,
the key is no longer installed through a `.deb` with maintainer scripts, and it is trusted only for `php-sury.list`
(`signed-by=`), not for every repository.

## Rotation

If Sury rotates the key the switch aborts with `Sury key fingerprint MISMATCH ... Nothing was changed`. After verifying the
new fingerprint yourself either edit `sury-key.fpr` or run `clp-phpctl switch <ver> sury --accept-sury-key=<40-hex fingerprint>`
(CLI only; the web helper never passes it).
