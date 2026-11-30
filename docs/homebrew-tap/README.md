# AliSnow Homebrew tap

The cask in this directory is ready for the published 1.3.2 DMG. A maintainer with an authenticated GitHub CLI can bootstrap the public tap from the AliSnow checkout:

    gh repo create Alizhan-T/homebrew-tap --public --add-readme
    gh api --method PUT repos/Alizhan-T/homebrew-tap/contents/Casks/alisnow.rb -f message='Add AliSnow cask' -f content="$(base64 < docs/homebrew-tap/Casks/alisnow.rb | tr -d '\n')"

Once the tap exists, users can install with one command:

    brew install --cask Alizhan-T/tap/alisnow

The release workflow updates the tap after the stable DMG is published. Configure HOMEBREW_TAP_TOKEN as an Actions secret on AliSnow with Contents read/write permission on the tap repository only. The normal AliSnow workflow token cannot write to a second repository.
