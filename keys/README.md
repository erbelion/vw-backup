# keys/

Optional. Mount it read-only at `/keys` if you use `ENCRYPTION_PUBKEY_FILE`
(see the commented-out volume in `compose.dev.yaml`).

With age you usually don't need it: put the public key straight into
`ENCRYPTION_PUBKEY=age1...` in `.env`. Use a file when you prefer that, or for OpenPGP:

- `backup.pub` (default `ENCRYPTION_PUBKEY_FILE=/keys/backup.pub`):
  age recipients or SSH public keys, one per line (`age-keygen -y backup.key > keys/backup.pub`)
- OpenPGP public key, armored or binary (`gpg --armor --export you@example.com > keys/backup.asc`,
  then `ENCRYPTION_PUBKEY_FILE=/keys/backup.asc`); gpg is used automatically

Everything in this directory except this README is git-ignored.
**Never put a private key here**; it does not belong on the server.
