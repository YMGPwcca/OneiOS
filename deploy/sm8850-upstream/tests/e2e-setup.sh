#!/bin/bash
# Build the stateful fake Android device used by the production transaction end-to-end test.
set -euo pipefail
DEV=/tmp/oneios-e2e/device
rm -rf /tmp/oneios-e2e
mkdir -p /tmp/oneios-e2e/repo/out/sm8850-qual
mkdir -p "$DEV/data/adb/oneios-m3q-framework/image/overlay/userland" \
    "$DEV/data/adb/oneios-m3q-framework/image/trust" \
    "$DEV/data/adb/oneios-m3q-framework/data" \
    "$DEV/data/local/tmp/oneios/bin" \
    "$DEV/system/bin" "$DEV/proc/sys/kernel/random" \
    "$DEV/sys/class/power_supply/battery" "$DEV/sys/class/sec/sec-ap-thermistor"
mkdir -p "$DEV/usr" "$DEV/etc" "$DEV/dev"
ln -s usr/bin "$DEV/bin"
ln -s usr/lib "$DEV/lib"
ln -s usr/lib "$DEV/lib64"
chmod 700 "$DEV/data/adb/oneios-m3q-framework" "$DEV/data/adb/oneios-m3q-framework/image" "$DEV/data/adb/oneios-m3q-framework/data"
printf 'format=1\nversion=27.0.1\nbuild=24A446\n' > "$DEV/data/adb/oneios-m3q-framework/image.conf"
printf '#!/system/bin/sh\nexit 0\n' > "$DEV/data/adb/oneios-m3q-framework/oneios_switch.sh"
chmod 700 "$DEV/data/adb/oneios-m3q-framework/oneios_switch.sh"
for f in app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes; do
    printf '%s fixture\n' "$f" > "$DEV/data/adb/oneios-m3q-framework/image/$f"
done
for f in overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache; do
    printf '%s fixture\n' "$f" > "$DEV/data/adb/oneios-m3q-framework/image/$f"
done
( cd "$DEV/data/adb/oneios-m3q-framework/image" && sha256sum app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache > ../image.sha256 )
( cd "$DEV/data/adb/oneios-m3q-framework/image" && for f in app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache; do
    printf '%s %s\n' "$(stat -c '%d:%i:%s:%Y' "$f")" "$f"; done > ../image.ids )
chmod 600 "$DEV/data/adb/oneios-m3q-framework/image.sha256" "$DEV/data/adb/oneios-m3q-framework/image.ids"
truncate -s 8589934592 "$DEV/data/adb/oneios-m3q-framework/data/data.img"
printf 'chipid1\n' > "$DEV/data/adb/oneios-m3q-framework/data/unique-chip-id"
printf '41e05a0e-7488-4005-a3a8-9dd7353d5b56 77c9fe9cc4d84f58b8cea2cbc601ab52\n' > "$DEV/data/adb/oneios-m3q-framework/data.consumed"
chmod 600 "$DEV/data/adb/oneios-m3q-framework/data/data.img" "$DEV/data/adb/oneios-m3q-framework/data/unique-chip-id" "$DEV/data/adb/oneios-m3q-framework/data.consumed"
printf 'old stage\n' > "$DEV/data/local/tmp/oneios/marker"
printf '#!/system/bin/sh\nexit 0\n' > "$DEV/data/local/tmp/oneios/bin/oneios_root.sh"
printf 'old switch\n' > "$DEV/data/local/tmp/oneios/oneios_switch.sh"
chmod 700 "$DEV/data/local/tmp/oneios" "$DEV/data/local/tmp/oneios/bin"

# Android command stubs. They run inside the chroot with /system/bin first on PATH.
cat > "$DEV/system/bin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  ro.product.model) echo SM-S948B ;;
  ro.product.device) echo m3q ;;
  ro.soc.model) echo SM8850 ;;
  ro.build.fingerprint) echo 'samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys' ;;
  sys.boot_completed) echo 1 ;;
  init.svc.zygote|init.svc.zygote_secondary|init.svc.zygote_next) echo running ;;
  *) echo '' ;;
esac
EOF
cat > "$DEV/system/bin/pidof" <<'EOF'
#!/bin/sh
case "$1" in
  system_server) echo 22642 ;;
  *) exit 1 ;;
esac
EOF
cat > "$DEV/system/bin/getenforce" <<'EOF'
#!/bin/sh
echo Enforcing
EOF
cat > "$DEV/system/bin/id" <<'EOF'
#!/bin/sh
echo 0
EOF
cat > "$DEV/system/bin/dumpsys" <<'EOF'
#!/bin/sh
echo '    versionCode=172 minSdk=31 targetSdk=36'
EOF
cat > "$DEV/system/bin/setprop" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$DEV/system/bin/cp" <<'EOF'
#!/bin/sh
exec /usr/bin/cp --sparse=always "$@"
EOF
chmod +x "$DEV/system/bin/"*
printf 'oneios-fake-boot\n' > "$DEV/proc/sys/kernel/random/boot_id"
printf '308\n' > "$DEV/sys/class/power_supply/battery/temp"
printf '325\n' > "$DEV/sys/class/power_supply/battery/lrp"
printf '328\n' > "$DEV/sys/class/sec/sec-ap-thermistor/temperature"
printf '100.0 0.0\n' > "$DEV/proc/uptime"
echo ONEIOS_E2E_SETUP=PASS
