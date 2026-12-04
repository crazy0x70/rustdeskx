#!/usr/bin/env bash
set -euo pipefail

gradle_dir="${HOME}/.gradle"
init_dir="${gradle_dir}/init.d"
mkdir -p "${init_dir}"

cat > "${init_dir}/maven-central-mirror.gradle" <<'EOF'
beforeSettings { settings ->
    settings.pluginManagement.repositories {
        google()
        maven { url 'https://maven-central.storage-download.googleapis.com/maven2/' }
    }
}

allprojects {
    buildscript {
        repositories {
            google()
            maven { url 'https://maven-central.storage-download.googleapis.com/maven2/' }
        }
    }
    repositories {
        google()
        maven { url 'https://maven-central.storage-download.googleapis.com/maven2/' }
    }
}
EOF

gradle_props="${gradle_dir}/gradle.properties"
touch "${gradle_props}"
if [ -s "${gradle_props}" ] && [ -n "$(tail -c 1 "${gradle_props}")" ]; then
  printf '\n' >> "${gradle_props}"
fi

for entry in \
  "systemProp.org.gradle.internal.http.connectionTimeout=120000" \
  "systemProp.org.gradle.internal.http.socketTimeout=120000"
do
  key="${entry%%=*}"
  key_regex="${key//./\\.}"
  if ! grep -Eq "^[[:space:]]*${key_regex}[[:space:]]*=" "${gradle_props}"; then
    printf '%s\n' "${entry}" >> "${gradle_props}"
  fi
done
