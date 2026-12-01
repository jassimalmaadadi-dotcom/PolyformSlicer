# Security and privacy

Report suspected vulnerabilities through the repository’s **Security → Report a vulnerability** form if private reporting is enabled. If the form is unavailable, use a private contact channel already established with the maintainer. Keep access codes, certificates with private keys, tokens, addresses, serial numbers, project archives and raw logs out of public issues.

## Data and trust

Editable projects, slicing work and recovery live on the iPad. A print can transfer a job to the chosen printer or Companion. On Windows, pairing secrets use per-user DPAPI and restricted filesystem permissions. The Mac uses platform credentials and a signed Companion identity. Test keys and protocol vectors must be synthetic and disposable.

Non-local access uses the deployment operator’s relay. Network services process connection metadata such as addresses, timing and traffic volume. Privacy claims must account for the deployed relay, its logging settings, the configured endpoints and the actual client version. Operating a relay does not by itself establish an assurance that an operator has zero access to every kind of data.

Never depend on a discovery name or a local address alone to authenticate a printer. Keep model restrictions, transport checks, credential rotation and the durable record of ambiguous operations in place. A failed acknowledgment is insufficient evidence that a printer did nothing.

## Release handling

Public source is assembled from an explicit manifest into a new directory. Private history, signing material, user projects, deployment configuration and test captures belong outside the public repository. Scan the materialized files and the proposed publication history before the first push. If a real credential is found, revoke or rotate it at the issuer and inspect its use. Removing a file from the latest tree cannot revoke copies already shared.

Review pinned dependencies and release signatures for each tag. [Dependency inventory](docs/release/dependencies.json) · [Release checklist](docs/release/RELEASING.md)
