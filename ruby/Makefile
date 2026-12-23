.PHONY: build test clean inspect install-check

build:

test:
	ruby test/station_test.rb
	ruby test/placement_test.rb
	ruby test/exposure_test.rb
	ruby test/conform_test.rb
	ruby test/construct_test.rb
	ruby test/quickstart_test.rb
	ruby test/retrofit_test.rb
	ruby test/attach_test.rb
	ruby test/bytes_test.rb
	ruby test/attach_daemon_test.rb

clean:

inspect:
	@ruby --version

install-check:
	python3 ../tools/ruby-install-check.py
