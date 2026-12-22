PROFILE ?= release

.PHONY: build package notarize \
        build-direct build-store \
        package-direct installer-direct notarize-direct \
        archive-store test audit-store

# Backward-compatible defaults target Direct distribution
build: build-direct
package: package-direct
notarize: notarize-direct

build-direct:
	./scripts/build-app.sh "$(PROFILE)"

package-direct:
	./scripts/build-app.sh "$(PROFILE)" --dmg

# Optional enterprise distribution. The public release publishes the DMG.
installer-direct: build-direct
	./scripts/build-installer.sh build/direct/ScreenSwoop.app build/direct/ScreenSwoop.pkg

notarize-direct:
	./scripts/build-app.sh "$(PROFILE)" --notarize

build-store:
	./scripts/build-store.sh "$(PROFILE)"

archive-store:
	./scripts/build-store.sh "$(PROFILE)" --archive

test:
	./driver/test.sh
	./driver/camera/test.sh
	swift test --package-path Packages/SwiftDeskKit
	swift test --package-path app

audit-store:
	./scripts/audit-store.sh build/store/ScreenSwoop.app
