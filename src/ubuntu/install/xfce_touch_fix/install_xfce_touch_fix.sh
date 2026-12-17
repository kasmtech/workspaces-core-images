#!/usr/bin/env bash

set -euo pipefail

# Prebuilt binary published by the xfce_touch_fix repo pipeline (master branch only).
COMMIT_ID="d926cfd5a66b9578c4ac7a92ef0618ba0759f2c5"
BRANCH="master"
COMMIT_ID_SHORT=$(echo "${COMMIT_ID}" | cut -c1-6)

INSTALL_DIR="${STARTUPDIR}/xfce_touch_fix"
ARCH=$(arch | sed 's/aarch64/arm64/g' | sed 's/x86_64/amd64/g')

if [[ "${DISTRO}" == "alpine" ]]; then
  LIBC="musl"
else
  LIBC="glibc"
fi

echo "Install runtime libraries for xfce_touch_fix"
if [[ "${DISTRO}" == @(ubuntu|debian|kali|parrotos7) ]]; then
  apt-get update
  apt-get install -y --no-install-recommends libx11-6 libxi6 libxtst6
  apt-get clean
  rm -rf /var/lib/apt/lists/*
elif [[ "${DISTRO}" == @(fedora42|fedora43) ]]; then
  dnf install -y libX11 libXi libXtst
  dnf clean all
elif [[ "${DISTRO}" == @(oracle8|oracle9|rhel9|rockylinux8|rockylinux9|almalinux8|almalinux9) ]]; then
  yum install -y libX11 libXi libXtst
  yum clean all
elif [[ "${DISTRO}" == "opensuse" ]]; then
  zypper install -yn libX11-6 libXi6 libXtst6
  zypper clean --all
elif [[ "${DISTRO}" == "alpine" ]]; then
  apk add --no-cache libx11 libxi libxtst
fi

echo "Download xfce_touch_fix ${BRANCH}:${COMMIT_ID} (${ARCH}, ${LIBC})"
mkdir -p "${INSTALL_DIR}"
wget -O- "https://kasmweb-build-artifacts.s3.amazonaws.com/xfce_touch_fix/${COMMIT_ID}/xfce_touch_fix_${ARCH}_${LIBC}_${BRANCH}.${COMMIT_ID_SHORT}.tar.gz" | tar -xvz -C "${INSTALL_DIR}/"
chmod 755 "${INSTALL_DIR}/xfce-touch-fixer"
echo "${BRANCH}:${COMMIT_ID}" > "${INSTALL_DIR}/xfce_touch_fix.version"
