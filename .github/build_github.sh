# Move LiveContainer to the packaging folder.
mv "$archive_path.xcarchive/Products/Applications" Payload

# Keep the standalone BariStore IPA free of the optional SideStore support
# framework. The combined LiveContainer+SideStore IPA is no longer built.
mkdir tmp
mv Payload/LiveContainer.app/Frameworks/SideStoreSupport.framework ./tmp
zip -r "$scheme.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"
mv ./tmp/SideStoreSupport.framework Payload/LiveContainer.app/Frameworks
