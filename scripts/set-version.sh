#!/bin/sh

set -eu

usage() {
  echo "Usage: $0 <marketing-version> [build-number]" >&2
  echo "Example: $0 1.0.1 42" >&2
}

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  usage
  exit 64
fi

marketing_version=$1
build_number=${2:-}

case "$marketing_version" in
  ''|*[!0-9.]*|.*|*..*|*.)
    echo "Invalid marketing version: $marketing_version" >&2
    exit 64
    ;;
esac

component_count=$(printf '%s' "$marketing_version" | awk -F. '{ print NF }')
if [ "$component_count" -lt 2 ] || [ "$component_count" -gt 3 ]; then
  echo "Marketing version must contain two or three numeric components." >&2
  exit 64
fi

if [ -n "$build_number" ]; then
  case "$build_number" in
    ''|*[!0-9]*)
      echo "Build number must be a positive integer." >&2
      exit 64
      ;;
  esac

  if [ "$build_number" -lt 1 ]; then
    echo "Build number must be greater than zero." >&2
    exit 64
  fi
fi

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository_root=$(CDPATH= cd -- "$script_dir/.." && pwd)
cd "$repository_root"

project_file=a.xcodeproj/project.pbxproj

if [ ! -f "$project_file" ]; then
  echo "Missing Xcode project file: $project_file" >&2
  exit 1
fi

replace_build_setting() {
  setting_name=$1
  setting_value=$2

  setting_count=$(sed -n "s/^[[:space:]]*$setting_name = [^;]*;/match/p" "$project_file" | wc -l | tr -d ' ')
  if [ "$setting_count" -eq 0 ]; then
    echo "Missing $setting_name in $project_file." >&2
    exit 1
  fi

  SETTING_NAME="$setting_name" SETTING_VALUE="$setting_value" perl -pi -e '
    s/^(\s*\Q$ENV{SETTING_NAME}\E = )[^;]*;/$1$ENV{SETTING_VALUE};/
  ' "$project_file"

  mismatched_count=$(sed -n "/^[[:space:]]*$setting_name = /p" "$project_file" \
    | sed -n "/^[[:space:]]*$setting_name = $setting_value;$/!p" \
    | wc -l \
    | tr -d ' ')
  if [ "$mismatched_count" -ne 0 ]; then
    echo "Could not set every $setting_name to $setting_value." >&2
    exit 1
  fi
}

replace_build_setting MARKETING_VERSION "$marketing_version"

if [ -n "$build_number" ]; then
  replace_build_setting CURRENT_PROJECT_VERSION "$build_number"
fi

echo "Version configured: $marketing_version${build_number:+ ($build_number)}"
