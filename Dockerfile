# CloudPanel test container (systemd-based).
#
# CloudPanel is not container-native: its installer expects a full OS with
# systemd, nginx, PHP-FPM, MySQL/MariaDB, ufw, etc. So this image is just a
# clean Ubuntu with systemd, and the official installer runs on FIRST BOOT
# (see docker/clp-firstboot.sh). Everything lives in the container's own
# filesystem, so it survives stop/start, Docker restarts and reboots.
# Use ./clp.sh snapshot / restore for rollback points.
#
# Build args (override in docker-compose.yml or with --build-arg):
#   UBUNTU_VERSION    24.04 (default). 22.04 also supported by CloudPanel.
#   DB_ENGINE         MYSQL_8.4 (default) | MYSQL_8.0 | MARIADB_11.4 | ...
#   INSTALLER_SHA256  Pin from https://www.cloudpanel.io/docs/v2/getting-started/other/
#                     CloudPanel changes it on every installer release; the
#                     first boot fails loudly if it no longer matches.

ARG UBUNTU_VERSION=24.04
FROM ubuntu:${UBUNTU_VERSION}

ARG DB_ENGINE=MYSQL_8.4
ARG INSTALLER_SHA256=8146dbe0a488e7088b04071b0c34d59aa0ab1fe9dcec382d395fd155c9e6c476

ENV container=docker \
    DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8

# Same prerequisites CloudPanel's docs list, plus systemd and a few debug tools.
RUN apt-get update \
 && apt-get -y upgrade \
 && apt-get -y install --no-install-recommends \
      systemd systemd-sysv dbus \
      curl wget sudo ca-certificates lsb-release gnupg \
      iproute2 iputils-ping procps cron less nano \
      openssh-server apparmor \
 && apt-get clean && rm -rf /var/lib/apt/lists/* \
 # The Ubuntu image ships a policy-rc.d that blocks service starts; the
 # CloudPanel package needs its services to start during install.
 && rm -f /usr/sbin/policy-rc.d

# Strip units that make no sense (or hang) inside a container.
RUN find /etc/systemd/system /usr/lib/systemd/system \
      -path '*.wants/*' \
      \( -name 'systemd-udev*' -o -name 'systemd-logind*' -o -name '*getty*' \
         -o -name 'systemd-update-utmp*' -o -name 'systemd-resolved*' \) \
      -delete \
 && systemctl mask \
      systemd-udevd.service systemd-udevd-kernel.socket systemd-udevd-control.socket \
      systemd-udev-trigger.service systemd-logind.service \
      getty.target console-getty.service getty@.service serial-getty@.service \
      sys-kernel-debug.mount sys-kernel-tracing.mount dev-hugepages.mount

# Swap belongs to the Docker VM, not the container. CloudPanel installs
# dphys-swapfile and its postinst runs `swapoff -a` under `set -e`; in a
# privileged container that targets the VM's swap, fails (exit 32) and leaves
# the cloudpanel package half-configured. Make swapon/swapoff no-ops here.
RUN for b in swapon swapoff; do \
      dpkg-divert --local --rename --add /usr/sbin/$b \
      && printf '#!/bin/sh\n# container: swap is managed by the Docker host\nexit 0\n' > /usr/sbin/$b \
      && chmod 0755 /usr/sbin/$b; \
    done

# Settings for the first-boot installer (systemd units don't see Docker's env).
RUN printf 'DB_ENGINE=%s\nINSTALLER_SHA256=%s\n' "${DB_ENGINE}" "${INSTALLER_SHA256}" \
      > /etc/clp-container.env

COPY docker/clp-firstboot.sh /usr/local/bin/clp-firstboot.sh
COPY docker/clp-firstboot.service /etc/systemd/system/clp-firstboot.service
RUN chmod 0755 /usr/local/bin/clp-firstboot.sh \
 && systemctl enable clp-firstboot.service

# CloudPanel UI 8443, nginx 80/443.
EXPOSE 80 443 8443

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
