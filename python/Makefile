.PHONY: build test clean inspect install-check

build:

test:
	PYTHONPATH=.:tests python3 -m unittest discover -s tests -v

clean:
	rm -rf **/__pycache__

inspect:
	@python3 --version

install-check:
	python3 ../tools/python-install-check.py
