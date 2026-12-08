# CrowdSec publishes the nftables firewall bouncer as a release binary and
# distro packages, not as a container image, so the installer builds this small
# one on the host. The pin is the release tarball's SHA-256 (taken from the
# GitHub release when this version was adopted); a mismatch fails the build.
# To move versions: update BOUNCER_VERSION and both checksums here and the tag
# of "cs-firewall-bouncer" in versions/manifest.json.
FROM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f

ARG TARGETARCH
ARG BOUNCER_VERSION=v0.0.38
ARG SHA256_amd64=3cb7ca302438ede690849218d585dee6cbba7915982f79f3dd45024a9eced31e
ARG SHA256_arm64=5da2f17c05d042748fbc8eed9b8c3dfaeeac571c81b087a600fa2ba226c2116c

RUN set -eu; \
    arch="${TARGETARCH:-$(uname -m | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')}"; \
    case "$arch" in \
      amd64) sum="$SHA256_amd64" ;; \
      arm64) sum="$SHA256_arm64" ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    wget -qO /tmp/b.tgz "https://github.com/crowdsecurity/cs-firewall-bouncer/releases/download/${BOUNCER_VERSION}/crowdsec-firewall-bouncer-linux-${arch}.tgz"; \
    echo "$sum  /tmp/b.tgz" | sha256sum -c -; \
    tar -xzf /tmp/b.tgz -C /tmp; \
    install -m 0755 "/tmp/crowdsec-firewall-bouncer-${BOUNCER_VERSION}/crowdsec-firewall-bouncer" /usr/local/bin/crowdsec-firewall-bouncer; \
    rm -rf /tmp/b.tgz /tmp/crowdsec-firewall-bouncer-*

ENTRYPOINT ["/usr/local/bin/crowdsec-firewall-bouncer", "-c", "/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml"]
