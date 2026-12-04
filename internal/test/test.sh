#!/bin/bash
set -e
ROOTDIR=`dirname "$0"`
ROOTDIR=`cd "$ROOTDIR/../.." && pwd`
source "$ROOTDIR/internal/lib/library.sh"
source "$ROOTDIR/internal/lib/distro_info.sh"

# DON'T SET ENVIRONMENT VARIABLES HERE!
# Set them in internal/test/misc/init.sh instead. Otherwise
# environment variables won't be available in the debugging
# console.

if ls /output/*enterprise* >/dev/null 2>/dev/null; then
	if [[ ! -e /etc/passenger-enterprise-license ]]; then
		echo "ERROR: please set a Passenger Enterprise license key with -e."
		exit 1
	fi
fi

echo
header "Installing packages..."
# Allows installing passenger-doc
echo '%_excludedocs 0' > /etc/rpm/macros.imgcreate
run sed -i 's/nodocs//' /etc/yum.conf /etc/dnf/dnf.conf

if [ "$DISTRIBUTION" != rocky10 ]; then
	run dnf module reset nginx
	run dnf module enable -y nginx:$(dnf module list nginx | grep -Ee '^nginx.*[0-9\.]+' | cut -d ' ' -f 2 | sort -V | tail -1)
fi
shopt -s nullglob
run dnf install -y /output/*.${RPM_ARCH}.rpm /output/*.noarch.rpm
shopt -u nullglob
# Installed here as well as in the testbox images, so that tests also work with
# testbox images built before mod_session was added to them. Apache integration
# tests need it for mod_session, mod_session_cookie and mod_auth_form.
run dnf install -y mod_session

echo
header "Preparing Passenger source code..."
# /passenger is mounted read-only, but 'rake' may have to create files, e.g.
# to generate documentation files. So we copy it to a temporary directory
# which is writable.
run rm -rf /tmp/passenger
if [[ -e /passenger/.git ]]; then
	run setuser app mkdir /tmp/passenger
	echo "+ cd /passenger"
	cd /passenger
	echo "+ Git copying to /tmp/passenger"
	(
		set -o pipefail
		git config --global --add safe.directory '*'
		git archive --format=tar HEAD | setuser app tar -C /tmp/passenger -x
		submodules=`git submodule status | awk '{ print $2 }'`
		for submodule in $submodules; do
			echo "+ Git copying submodule $submodule"
			pushd $submodule >/dev/null
			mkdir -p /tmp/passenger/$submodule
			git archive --format=tar HEAD | setuser app tar -C /tmp/passenger/$submodule -x
			popd >/dev/null
		done
	)
	if [[ $? != 0 ]]; then
		exit 1
	fi
else
	run setuser app cp -R /passenger /tmp/passenger
fi
echo "+ cd /tmp/passenger"
cd /tmp/passenger

echo
header "Preparing system..."
run setuser app mkdir -p $CCACHE_DIR
echo "+ Updating /etc/hosts"
cat /system/internal/test/misc/hosts.conf >> /etc/hosts
APACHE_VERSION=`rpm -qi httpd | grep Version | awk '{ print $3 }'`
if ruby -e 'exit(ARGV[0] >= ARGV[1])' "$APACHE_VERSION" 2.4; then
	run cp /system/internal/test/apache/apache-24.conf /etc/httpd/conf.d/
	run chmod 644 /etc/httpd/conf.d/apache-24.conf
else
	run cp /system/internal/test/apache/apache-pre-24.conf /etc/httpd/conf.d/
	run chmod 644 /etc/httpd/conf.d/apache-pre-24.conf
fi
run setuser app chmod 755 /home/app
run setuser app mkdir -p /cache/test-$DISTRIBUTION/bundle
run setuser app mkdir -p /cache/test-$DISTRIBUTION/node_modules
run setuser app ln -s /cache/test-$DISTRIBUTION/node_modules node_modules
run setuser app rake test:install_deps DOCTOOLS=no DEPS_TARGET=/cache/test-$DISTRIBUTION/bundle BUNDLE_ARGS="-j 4"
CONFIG_SUFFIX="-dynamic"
if ! ls /output/*enterprise* >/dev/null 2>/dev/null; then
	run setuser app cp /system/internal/test/misc/config-oss$CONFIG_SUFFIX.json test/config.json
else
	run setuser app cp /system/internal/test/misc/config-enterprise$CONFIG_SUFFIX.json test/config.json
fi
find /var/lib/nginx -type d | xargs --no-run-if-empty chmod o+rwx
find /var/lib/nginx -type f | xargs --no-run-if-empty chmod o+rw

if $DEBUG_CONSOLE; then
	echo
	echo "---------------------------------------------"
	echo "A debugging console will now be opened for you."
	echo
	# Do not trigger the debugging console that will be called on failure.
	bash -l || true
	exit 0
fi

echo
header "Running tests..."

run env BUNDLE_GEMFILE=/pra/Gemfile bundle exec \
	rspec -f d -c --tty /system/internal/test/system_web_server_test.rb
# The Nginx instance launched by system_web_server_test.rb may have created subdirectories
# in /var/lib/nginx. We relax their permissions here because subsequent tests run Nginx
# as the 'app' user. /var/log/nginx is only relaxed now: Passenger refuses to write
# its log file as root in a directory that others can modify, which would make
# the Nginx run as root in system_web_server_test.rb fail.
echo "+ Relaxing permissions in /var/lib/nginx and /var/log/nginx"
find /var/{log,lib}/nginx -type d | xargs --no-run-if-empty chmod o+rwx
find /var/{log,lib}/nginx -type f | xargs --no-run-if-empty chmod o+rw

run passenger-config validate-install --auto --validate-apache2
run setuser app bundle exec rake -j$COMPILE_CONCURRENCY \
	test:integration:native_packaging PRINT_FAILED_COMMAND_OUTPUT=1
run setuser app env PASSENGER_LOCATION_CONFIGURATION_FILE=`passenger-config --root` \
	bundle exec rake -j$COMPILE_CONCURRENCY test:integration:apache2
run setuser app env PASSENGER_LOCATION_CONFIGURATION_FILE=`passenger-config --root` \
	bundle exec rake -j$COMPILE_CONCURRENCY test:integration:nginx
