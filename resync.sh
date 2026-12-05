#!/bin/bash
# Copyright (c) 2016-2026 Crave.io Inc. All rights reserved

repo --version
cd .repo/repo
git pull -r
cd -
repo --version


main() {
    # Run repo sync command and capture the output
    find .repo -name '*.lock' -delete
 # #  ls prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9
  #  ls prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9
  #  grep -q "android-17" .repo/manifests/default.xml && rm -rf prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9 prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9 || true
 #   ls prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9
 #   ls prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9
    repo sync -c -j64 --force-sync --no-clone-bundle --no-tags --prune --optimized-fetch --force-remove-dirty 2>&1 | tee $(pwd)/output.txt

 if ! grep -qe "Failing repos\|uncommitted changes are present" $(pwd)/output.txt ; then
         echo "All repositories synchronized successfully."
         return 0
    else
        rm -f deleted_repositories.txt
    fi

    # Check if there are any failing repositories
    if grep -q "Failing repos" $(pwd)/output.txt ; then
        echo "Deleting failing repositories..."
        # Extract failing repositories from the error message and echo the deletion path
        while IFS= read -r line; do
            # Extract repository name and path from the error message
            repo_info=$(echo "$line" | awk -F': ' '{print $NF}')
            repo_path=$(dirname "$repo_info")
            repo_name=$(basename "$repo_info")
            # Save the deletion path to a text file
            echo "Deleted repository: $repo_info" | tee -a deleted_repositories.txt
            # Delete the repository
            rm -rf "$repo_path/$repo_name"
            rm -rf ".repo/project/$repo_path/$repo_name"/*.git
        done <<< "$(cat $(pwd)/output.txt | awk '/Failing repos.*:/ {flag=1; next} /Try/ {flag=0} flag' | sort -u)"
    fi

    # Check if there are any failing repositories due to uncommitted changes
    if grep -q "uncommitted changes are present" $(pwd)/output.txt ; then
        echo "Deleting repositories with uncommitted changes..."

        # Extract failing repositories from the error message and echo the deletion path
        while IFS= read -r line; do
            # Extract repository name and path from the error message
            repo_info=$(echo "$line" | awk -F': ' '{print $2}')
            repo_path=$(dirname "$repo_info")
            repo_name=$(basename "$repo_info")
            # Save the deletion path to a text file
            echo "Deleted repository: $repo_info" | tee -a deleted_repositories.txt
            # Delete the repository
            rm -rf "$repo_path/$repo_name"
            rm -rf ".repo/project/$repo_path/$repo_name"/*.git
        done <<< "$(cat $(pwd)/output.txt | grep 'uncommitted changes are present')"
    fi

    # Re-sync all repositories after deletion
    echo "Re-syncing all repositories..."
    find .repo -name '*.lock' -delete
    repo sync -c -j64 --force-sync --no-clone-bundle --no-tags --prune --optimized-fetch --force-remove-dirty || echo "⚠ Re-sync finished with errors, continuing..."
}

main $*
