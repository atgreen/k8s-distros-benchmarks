# shellcheck shell=bash
# gr8s — one binary holds the whole cluster: API server, controllers, scheduler,
# kubelet, an embedded containerd and runc, an eBPF dataplane in place of a CNI
# plus kube-proxy, cluster DNS and the datastore. Installed with the release's
# own install.sh as gr8s-server.service, the systemd path its docs support.
#
# Datastore: gr8s's own store inside that process (Raft-replicated once there
# are members). It cannot run on etcd, so --datastore=etcd changes nothing and
# run.sh leaves gr8s out of the etcd suite rather than give it an etcd row.
#
# The server listens on every address, like the other distros' defaults — not
# the packaged single-machine form with --listen 127.0.0.1, which no other
# machine can join.
#
# Ubuntu ships no kubectl and gr8s does not embed one, so the leg installs the
# upstream binary for the lock's Kubernetes release (~60 MB in Disk used,
# which kubeadm's apt kubectl and k3s/RKE2's bundled one also carry).
#
# BENCH_GR8S_BINARY=path installs that gr8s executable in place of the release's,
# still through the release's install.sh, to measure an unreleased build. Its row is
# the variant gr8s-build=<BENCH_GR8S_LABEL, else the binary's SHA-256 prefix>, so
# report.py never averages it with a release.
guest_kubectl() { printf 'export KUBECONFIG=/etc/gr8s/kubeconfig; /usr/local/bin/kubectl'; }

variant_suffix() { # see lib.sh:variant_parts
  local build
  build="$(meta_get gr8s gr8s_build)"
  if [ -n "$build" ]; then printf 'gr8s-build=%s\n' "$build"; fi
}

phase_pre() {
  [ -n "${GR8S_VERSION:-}" ] || die "GR8S_VERSION unresolved"
}

# gr8s_tarball_sha — the lock's checksum, or for an overridden version the one
# that release publishes (it is not in the lock).
gr8s_tarball_sha() {
  if [ "$GR8S_VERSION" = "$(lock_declared GR8S_VERSION)" ]; then
    lock_get GR8S_SHA256
  else
    curl -fsSL --max-time 30 "https://github.com/atgreen/gr8s/releases/download/${GR8S_VERSION}/SHA256SUMS" \
      | awk -v n="gr8s-${GR8S_VERSION#v}-linux-amd64.tar.gz" '$2 == n {print $1}'
  fi
}

phase_install() {
  local d=gr8s work tarball url sha kver
  work="$(state_dir "$d")/gr8s"; mkdir -p "$work"
  url="https://github.com/atgreen/gr8s/releases/download/${GR8S_VERSION}/gr8s-${GR8S_VERSION#v}-linux-amd64.tar.gz"
  tarball="$work/$(basename "$url")"
  sha="$(gr8s_tarball_sha || true)"
  [ -n "$sha" ] || die "$d: no checksum for $url — make versions-refresh"

  if [ ! -s "$tarball" ]; then
    log "$d: fetching gr8s ${GR8S_VERSION}"
    curl -fL --retry 3 --max-time 900 -o "$tarball.part" "$url" \
      || die "$d: could not download $url"
    mv "$tarball.part" "$tarball"
  fi
  printf '%s  %s\n' "$sha" "$tarball" | sha256sum -c - >/dev/null 2>&1 \
    || die "$d: $tarball does not match its SHA-256 — refusing to run it"
  vm_scp "$d" "$tarball" /tmp/gr8s.tar.gz || die "$d: could not copy the gr8s tarball into the VM"
  local build=""
  if [ -n "${BENCH_GR8S_BINARY:-}" ]; then
    [ -x "$BENCH_GR8S_BINARY" ] || die "$d: BENCH_GR8S_BINARY '$BENCH_GR8S_BINARY' is not an executable"
    build="${BENCH_GR8S_LABEL:-$(sha256sum "$BENCH_GR8S_BINARY" | cut -c1-12)}"
    log "$d: installing local build '$build' ($BENCH_GR8S_BINARY) in place of the release binary"
    vm_scp "$d" "$BENCH_GR8S_BINARY" /tmp/gr8s-build || die "$d: could not copy $BENCH_GR8S_BINARY into the VM"
  fi
  record_meta "$d" "$(jq -n --arg b "$build" '{gr8s_build:$b}')"

  kver="$(lock_get K8S_VERSION)"
  [ -n "$kver" ] || die "$d: K8S_VERSION unresolved — needed for kubectl"
  vm_run "$d" "set -e
    cd /tmp
    curl -fsSLo kubectl https://dl.k8s.io/release/${kver}/bin/linux/amd64/kubectl
    echo \"\$(curl -fsSL https://dl.k8s.io/release/${kver}/bin/linux/amd64/kubectl.sha256)  kubectl\" | sha256sum -c - >/dev/null
    install -m 0755 kubectl /usr/local/bin/kubectl
    mkdir -p /tmp/gr8s && tar -xzf gr8s.tar.gz -C /tmp/gr8s --strip-components=1
    if [ -f /tmp/gr8s-build ]; then install -m 0755 /tmp/gr8s-build /tmp/gr8s/gr8s; rm -f /tmp/gr8s-build; fi
    cd /tmp/gr8s
    INSTALL_GR8S_BINARY=/tmp/gr8s/gr8s INSTALL_GR8S_MODE=server INSTALL_GR8S_READY_TIMEOUT=120 \
      INSTALL_GR8S_EXEC_ARGS='serve --state-directory /var/lib/gr8s/server --kubeconfig /etc/gr8s/kubeconfig' \
      ./install.sh
    systemctl is-active --quiet gr8s-server
    rm -rf /tmp/gr8s /tmp/gr8s.tar.gz /tmp/kubectl
  " || die "$d: gr8s install failed (journalctl -u gr8s-server in the VM; $(state_dir "$d")/serial.log)"
  [ "$DATASTORE" != etcd ] || log "$d: has no etcd option — its own store is what this row measures"
}

phase_ready_check() {
  wait_node_ready gr8s || return 1
  record_installed_versions gr8s "${GR8S_VERSION}" "$(guest_version gr8s)"
}
