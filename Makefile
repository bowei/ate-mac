.PHONY: all bootstrap publish-bootstrap app dmg test clean

all: dmg

bootstrap:
	scripts/build-bootstrap.sh

publish-bootstrap: bootstrap
	scripts/publish-bootstrap.sh

app:
	scripts/build-app.sh

dmg: app
	scripts/build-dmg.sh

test:
	swift test --package-path app
	python3 -m unittest discover -s app/Tests/stats

clean:
	rm -rf build app/.build
