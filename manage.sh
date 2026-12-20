#!/bin/bash

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v gum >/dev/null || {
    echo "Error: gum is not installed."
    exit 1
}

command -v makepkg >/dev/null || {
    echo "Error: makepkg is not installed."
    exit 1
}

mapfile -t PACKAGES < <(
    find "$REPO_DIR" \
        -mindepth 2 \
        -maxdepth 2 \
        -name PKGBUILD \
        -printf '%h\n' |
        sort |
        xargs -r -n1 basename
)

if (( ${#PACKAGES[@]} == 0 )); then
    gum style --foreground 1 "No packages with a PKGBUILD found."
    exit 1
fi

ACTION="$(
    gum choose \
        "Install / Update" \
        "Uninstall" \
        "Update AUR" \
        "Update Versions"
)"

case "$ACTION" in
    "Install / Update")
        mapfile -t SELECTED < <(
            gum choose \
                --no-limit \
                --header "Select packages to install/update:" \
                "${PACKAGES[@]}"
        )

        if (( ${#SELECTED[@]} == 0 )); then
            exit 0
        fi

        for package in "${SELECTED[@]}"; do
            PACKAGE_DIR="$REPO_DIR/$package"

            gum style \
                --border rounded \
                --padding "0 1" \
                "$package"

            (
                cd "$PACKAGE_DIR"

                gum spin \
                    --spinner dot \
                    --title "Building $package..." \
                    -- \
                    makepkg -Cfs --noconfirm
            )

            PACKAGE_FILE="$(
                find "$PACKAGE_DIR" \
                    -maxdepth 1 \
                    -type f \
                    -name '*.pkg.tar.*' \
                    -printf '%T@ %p\n' |
                    sort -n |
                    tail -n1 |
                    cut -d' ' -f2-
            )"

            if [[ -z "$PACKAGE_FILE" ]]; then
                gum style \
                    --foreground 1 \
                    "Failed to find built package: $package"
                exit 1
            fi

            sudo pacman -U "$PACKAGE_FILE"
        done
        ;;

    "Uninstall")
        INSTALLED=()

        for package in "${PACKAGES[@]}"; do
            if pacman -Qq "$package" &>/dev/null; then
                INSTALLED+=("$package")
            fi
        done

        if (( ${#INSTALLED[@]} == 0 )); then
            gum style \
                --foreground 3 \
                "None of the repository packages are currently installed."
            exit 0
        fi

        mapfile -t SELECTED < <(
            gum choose \
                --no-limit \
                --header "Select packages to uninstall:" \
                "${INSTALLED[@]}"
        )

        if (( ${#SELECTED[@]} == 0 )); then
            exit 0
        fi

        gum confirm \
            "Uninstall ${#SELECTED[@]} package(s)?" ||
            exit 0

        sudo pacman -R "${SELECTED[@]}"
        ;;

    "Update AUR")
        mapfile -t SELECTED < <(
            gum choose \
                --no-limit \
                --header "Select packages to update on AUR:" \
                "${PACKAGES[@]}"
        )

        if (( ${#SELECTED[@]} == 0 )); then
            exit 0
        fi

        AUR_TMPDIR="$(mktemp -d)"

        cleanup() {
            rm -rf "$AUR_TMPDIR"
        }

        trap cleanup EXIT

        for package in "${SELECTED[@]}"; do
            PACKAGE_DIR="$REPO_DIR/$package"
            AUR_DIR="$AUR_TMPDIR/$package"
            AUR_URL="ssh://aur@aur.archlinux.org/$package.git"

            gum style \
                --border rounded \
                --padding "0 1" \
                "$package"

            if git ls-remote "$AUR_URL" &>/dev/null; then
                gum spin \
                    --spinner dot \
                    --show-error \
                    --title "Cloning AUR repository..." \
                    -- \
                    git clone "$AUR_URL" "$AUR_DIR"
            else
                mkdir -p "$AUR_DIR"

                (
                    cd "$AUR_DIR"
                    git init
                    git branch -M master
                    git remote add origin "$AUR_URL"
                )
            fi

            find "$AUR_DIR" \
                -mindepth 1 \
                -maxdepth 1 \
                ! -name .git \
                -exec rm -rf {} +

            # Copy only tracked/untracked-but-not-ignored files, so makepkg
            # artifacts (src/, pkg/, *.pkg.tar.zst, git mirrors) never reach the AUR
            (
                cd "$PACKAGE_DIR"
                git ls-files -z --cached --others --exclude-standard |
                    xargs -0 cp --parents -t "$AUR_DIR"
            )

            (
                cd "$AUR_DIR"

                makepkg --printsrcinfo > .SRCINFO

                git add -A

                if git diff --cached --quiet; then
                    gum style \
                        --foreground 3 \
                        "No changes to push."
                    exit 0
                fi

                git commit -m "Update $package"

                gum spin \
                    --spinner dot \
                    --show-error \
                    --title "Pushing $package to AUR..." \
                    -- \
                    git push -u origin master
            )
        done
        ;;

    "Update Versions")
        mapfile -t SELECTED < <(
            gum choose \
                --no-limit \
                --header "Select packages to update versions for:" \
                "${PACKAGES[@]}"
        )

        if (( ${#SELECTED[@]} == 0 )); then
            exit 0
        fi

        for package in "${SELECTED[@]}"; do
            PACKAGE_DIR="$REPO_DIR/$package"

            gum style \
                --border rounded \
                --padding "0 1" \
                "Updating version for $package"

            (
                cd "$PACKAGE_DIR"
                
                # Check if there's an update script first
                if [[ -f "update-version.sh" ]]; then
                    gum spin \
                        --spinner dot \
                        --title "Running custom update script..." \
                        -- \
                        ./update-version.sh
                else
                    # Robust version update approach that handles different PKGBUILD formats
                    gum spin \
                        --spinner dot \
                        --title "Attempting automatic version update..." \
                        -- \
                        bash -c '
                            # Function to safely extract repo name from PKGBUILD
                            get_repo_name() {
                                local pkgbuild_path="$1"
                                
                                # Try to read variables first (handles _name/_repo pattern)
                                local repo_var=$(grep "^_repo=" "$pkgbuild_path" 2>/dev/null | cut -d"=" -f2)
                                if [[ -n "$repo_var" ]]; then
                                    echo "$repo_var"
                                    return 0
                                fi

                                # Fallback: parse URL line directly
                                local url_line=$(grep "^url=" "$pkgbuild_path" 2>/dev/null)
                                if [[ -n "$url_line" ]]; then
                                    # Remove quotes and extract path after github.com/
                                    local repo_part=$(echo "$url_line" | sed "s/.*github\.com\///" | sed "s/\"//g")
                                    # If it still contains variables, fallback to simple extraction
                                    if [[ "$repo_part" == *"\${"* ]]; then
                                        # Extract the base name after the final slash
                                        echo "$repo_part" | sed "s/.*\///" | sed "s/\/.*//"
                                    else
                                        # Simple case - extract the repo name (but we want the last part)
                                        echo "$repo_part" | sed "s/.*\///"
                                    fi
                                    return 0
                                fi

                                # If nothing works, return empty
                                echo ""
                            }
                            
                            # Get repository information
                            REPO_USER="yorukai"
                            REPO_NAME=$(get_repo_name "PKGBUILD")
                            
                            if [[ -n "$REPO_NAME" ]]; then
                                echo "Repository: $REPO_USER/$REPO_NAME"
                                
                                # Fetch latest version from GitHub API
                                LATEST=$(curl -s https://api.github.com/repos/$REPO_USER/$REPO_NAME/releases/latest 2>/dev/null | grep -o "\"tag_name\": \"v[^\"]*\"" | cut -d"\"" -f4 | sed "s/v//")
                                
                                if [[ -n "$LATEST" ]]; then
                                    echo "Found version: $LATEST"
                                    
                                    # Update PKGBUILD with new version
                                    sed -i "s/^pkgver=.*/pkgver=$LATEST/" PKGBUILD
                                    echo "Updated to version $LATEST"
                                    
                                    # Automatically update SHA256 checksums using updpkgsums if available
                                    if command -v updpkgsums >/dev/null 2>&1; then
                                        echo "Updating SHA256 checksums with updpkgsums..."
                                        if updpkgsums 2>/dev/null; then
                                            echo "✓ SHA256 checksums updated successfully!"
                                        else
                                            echo "⚠️  Warning: updpkgsums failed to update checksums"
                                            echo "   You may need to manually run: updpkgsums"
                                        fi
                                    else
                                        echo "⚠️  Warning: updpkgsums not available, SHA256 checksums not updated"
                                    fi
                                    
                                    # Update .SRCINFO with latest information (including checksums)
                                    if command -v makepkg >/dev/null 2>&1; then
                                        echo "Updating .SRCINFO file..."
                                        if makepkg --printsrcinfo > .SRCINFO 2>/dev/null; then
                                            echo "✓ .SRCINFO updated successfully!"
                                        else
                                            echo "⚠️  Warning: Could not update .SRCINFO"
                                        fi
                                    else
                                        echo "⚠️  Warning: makepkg not available, .SRCINFO not updated"
                                    fi
                                else
                                    echo "Could not fetch latest version from GitHub API"
                                fi
                            else
                                echo "Could not extract repository information from PKGBUILD"
                            fi
                        '
                fi
                
                # Show updated PKGBUILD contents - clean and minimal display
                echo ""
                echo "Updated PKGBUILD contents:"
                echo "--------------------------"
                # Show pkgver line
                grep '^pkgver=' PKGBUILD
                # Show sha256sums lines cleanly (first line with opening bracket, then all content until closing bracket)
                echo "SHA256 checksums:"
                awk '/sha256sums/ {found=1} found && /)/ {print; found=0; exit} found' PKGBUILD
                echo "--------------------------"
            )
        done
        ;;
esac