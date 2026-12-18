ARG REGISTRY=docker.io
# images versions
ARG UBUNTU_IMAGE_VERSION=26.04
ARG COMPOSER_IMAGE_VERSION=2.10
ARG NODE_IMAGE_VERSION=22-alpine
# packages versions
ARG OPENJDK_VERSION=21
ARG PHP_VERSION=8.5
# composer no dev
ARG COMPOSER_NO_DEV=1

#----------------------------------------------------------------------
# Composer stage - PHP dependencies -------------------------------------
#----------------------------------------------------------------------
FROM ${REGISTRY}/library/composer:${COMPOSER_IMAGE_VERSION} AS composer

ARG COMPOSER_NO_DEV

WORKDIR /opt/validator-api
COPY composer.json composer.lock ./

# add --no-dev if COMPOSER_NO_DEV is 1 (for production)
RUN composer install $(if [ "${COMPOSER_NO_DEV}" = "1" ]; then echo --no-dev; fi) \
    --no-scripts \
    --prefer-dist \
    --optimize-autoloader \
    --no-interaction \
    --ignore-platform-req=ext-pcntl \
  && composer clear-cache

#----------------------------------------------------------------------
# Assets stage - front (demo) built with webpack --------------------------
#----------------------------------------------------------------------
FROM ${REGISTRY}/library/node:${NODE_IMAGE_VERSION} AS assets

WORKDIR /opt/validator-api
COPY package.json package-lock.json webpack.config.js ./
COPY assets ./assets
# produces public/build, public/vendor/validator-api-client, public/css, public/font, public/img and public/doc
RUN npm ci --no-audit --no-fund --ignore-scripts \
  && npm run build \
  && rm -rf node_modules

#----------------------------------------------------------------------
# Validator stage - validator-cli.jar ------------------------------------
#----------------------------------------------------------------------
# dedicated stage : layer cached as long as bin/install-validator.sh (version, sha256) is unchanged,
# and no curl in the final image (no install / purge of curl in the production stage).
FROM ${REGISTRY}/library/composer:${COMPOSER_IMAGE_VERSION} AS validator

COPY bin/install-validator.sh /tmp/install-validator.sh
RUN sh /tmp/install-validator.sh /opt/validator-cli.jar

#----------------------------------------------------------------------
# Source stage - application code ----------------------------------------
#----------------------------------------------------------------------
# tests/ (and its data) removed from production images (COMPOSER_NO_DEV=1) in this intermediate stage,
# so that no layer of the final image contains them.
FROM ${REGISTRY}/library/composer:${COMPOSER_IMAGE_VERSION} AS source

ARG COMPOSER_NO_DEV

WORKDIR /opt/validator-api
COPY . .
# front sources (built in the assets stage) : not needed at runtime
RUN rm -rf assets package.json package-lock.json webpack.config.js \
  && if [ "${COMPOSER_NO_DEV}" = "1" ]; then rm -rf tests .docker; fi

#----------------------------------------------------------------------
# Production application container ---------------------------------------
#----------------------------------------------------------------------
FROM ${REGISTRY}/library/ubuntu:${UBUNTU_IMAGE_VERSION}

# Redeclare build args for this stage
ARG PHP_VERSION
ARG OPENJDK_VERSION

# Metadata labels
LABEL description="validator-api - APIsation of Validator, a tool that allows to validate and normalize datasets according to a file mapping and a FeatureCatalog." \
      org.opencontainers.image.source="https://github.com/IGNF/validator-api"

# Environment variables
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=fr_FR.UTF-8 LC_ALL=fr_FR.UTF-8 LANGUAGE=fr_FR.UTF-8 \
    TZ=Europe/Paris \
    VALIDATOR_PATH=/opt/ign-validator/validator-cli.jar

# System setup: packages, locale (https://stackoverflow.com/a/41797247), trust store
RUN apt-get update -qq \
  && apt-get install --no-install-recommends -y \
    locales \
    ca-certificates \
  && echo "fr_FR.UTF-8 UTF-8" > /etc/locale.gen \
  && locale-gen fr_FR.UTF-8 \
  && update-locale LANG=fr_FR.UTF-8 LC_ALL=fr_FR.UTF-8 \
  && update-ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# Install required packages
RUN apt-get update -qq \
  # see https://github.com/debuerreotype/docker-debian-artifacts/issues/24
  # (openjdk install fails on minimal images without this directory)
  && mkdir -p /usr/share/man/man1 \
  && apt-get install --no-install-recommends -y \
    # System utilities
    unzip zip file \
    # Database client
    postgresql-client \
    # Apache2
    apache2 libapache2-mod-php${PHP_VERSION} \
    # PHP & extensions
    php${PHP_VERSION} \
    php${PHP_VERSION}-intl \
    php${PHP_VERSION}-mbstring \
    # (no php-opcache package: OPcache is built into PHP since 8.5)
    php${PHP_VERSION}-xml \
    php${PHP_VERSION}-pdo \
    php${PHP_VERSION}-pgsql \
    php${PHP_VERSION}-zip \
    php${PHP_VERSION}-curl \
    # java & ogr2ogr, required by validator-cli.jar
    openjdk-${OPENJDK_VERSION}-jre-headless gdal-bin \
  && apt-get upgrade -y --no-install-recommends \
  # Installed versions, traced in the build log (not pinned to the patch level)
  && . /etc/os-release && echo "Ubuntu ${VERSION}" \
  && dpkg-query -W -f='${Package} ${Version}\n' php${PHP_VERSION} apache2 \
    openjdk-${OPENJDK_VERSION}-jre-headless gdal-bin \
  && java -version \
  && ogrinfo --version \
  && apt-get autoremove -y \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

#----------------------------------------------------------------------
# Apache and PHP configuration -------------------------------------------
#----------------------------------------------------------------------

# Add helper script to start apache (https://github.com/docker-library/php)
COPY .docker/apache2-foreground /usr/local/bin/apache2-foreground
# Copy php configuration files
COPY .docker/php.ini /etc/php/${PHP_VERSION}/apache2/conf.d/99-app.ini
COPY .docker/php.ini /etc/php/${PHP_VERSION}/cli/conf.d/99-app.ini
# Copy apache configuration files
COPY .docker/apache-ports.conf /etc/apache2/ports.conf
COPY .docker/apache-security.conf /etc/apache2/conf-available/security.conf
COPY .docker/apache-vhost.conf /etc/apache2/sites-available/000-default.conf
# Set permissions for helper script and apache configuration files
RUN chmod +x /usr/local/bin/apache2-foreground \
  # Create apache2 repository (https://github.com/docker-library/php)
  && mkdir -p /var/run/apache2 /var/lock/apache2 /var/log/apache2 \
  && chown -R www-data:www-data /var/run/apache2 /var/lock/apache2 /var/log/apache2 \
  # Redirects logs to stdout / stderr (https://github.com/docker-library/php)
  && ln -sfT /dev/stderr /var/log/apache2/error.log \
  && ln -sfT /dev/stdout /var/log/apache2/access.log \
  && ln -sfT /dev/stdout /var/log/apache2/other_vhosts_access.log \
  # Enable Apache modules and configurations
  && a2enconf security \
  && a2enmod rewrite remoteip headers \
  # Reduced surface : modules and confs enabled by default on Ubuntu, not needed here (listing, /server-status,
  # negotiation, /icons alias, HTTP authentication, access by address or host name, Order/Allow syntax, CGI).
  # The vhost only uses "Require all granted|denied" (mod_authz_core) ; mod_env and mod_setenvif stay enabled.
  && a2dismod -f autoindex status negotiation alias auth_basic authn_file authn_core authz_user authz_host \
    access_compat \
  && a2disconf serve-cgi-bin other-vhosts-access-log \
  # PHP extensions never called by the application nor by its production dependencies : removed from mod_php
  # only. The command line keeps them (bin/console, phpunit needs xmlwriter, composer needs phar).
  && phpdismod -v ${PHP_VERSION} -s apache2 calendar ffi ftp gettext phar readline shmop sysvmsg sysvsem sysvshm \
    xmlreader xmlwriter xsl \
  # Build fails if the configuration is invalid or if a module exposed by recent flaws (mod_http2, mod_md,
  # mod_vhost_alias) or a module disabled above is loaded
  && apache2ctl configtest \
  && ! apache2ctl -M 2>/dev/null | grep -Eq '^ *(http2|md|vhost_alias|status|autoindex|negotiation|authz_host|access_compat)_module' \
  # Build fails if an extension removed above is still enabled for mod_php
  && [ -z "$(find /etc/php/${PHP_VERSION}/apache2/conf.d -regextype posix-extended \
    -regex '.*-(calendar|ffi|ftp|gettext|phar|readline|shmop|sysvmsg|sysvsem|sysvshm|xmlreader|xmlwriter|xsl)\.ini')" ]

#----------------------------------------------------------------------
# Setup /opt/ign-validator/validator-cli.jar
# (version and sha256 are defined in bin/install-validator.sh)
#----------------------------------------------------------------------
COPY --from=validator /opt/validator-cli.jar ${VALIDATOR_PATH}
RUN echo "validator-cli.jar version : $(java -jar ${VALIDATOR_PATH} version)" \
  && rm -rf /tmp/hsperfdata_root \
  # Build fails if curl is present in the image (no package must install it)
  && ! [ -e /usr/bin/curl ] \
  # Remove unused Canonical Pebble bundled in the Ubuntu base image
  # (vulnerable Go stdlib, not used: container runs via bin/application.sh)
  && rm -rf /usr/bin/pebble /var/lib/pebble

#----------------------------------------------------------------------
# Application setup
#----------------------------------------------------------------------
COPY --from=source /opt/validator-api /opt/validator-api
WORKDIR /opt/validator-api
# code, dependencies and assets owned by root (not writable by www-data, which only writes in var/)
COPY --from=composer /opt/validator-api/vendor ./vendor
COPY --from=assets /opt/validator-api/public ./public

#----------------------------------------------------------------------
# Prepare data storage
# (Note that /opt/validator-api/var/data is shared between containers)
#----------------------------------------------------------------------
RUN mkdir -p var/data/validations \
  && chown -R www-data:www-data var \
  && chmod -R +x bin

# ensure ogr2ogr can write in $HOME/.gdal ...
ENV HOME=/opt/validator-api/var

# Define volume for persistent data
VOLUME /opt/validator-api/var/data

#----------------------------------------------------------------------
# Security and final configuration ---------------------------------------
#----------------------------------------------------------------------

# Security: Run as non-root user
USER www-data

ENV APP_ENV=prod

# Version displayed in the OpenAPI specification (git tag, see .github/workflows/docker-publish.yml)
# (declared at the end not to invalidate the cache of the previous layers)
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}

EXPOSE 8000

# Use exec form for better signal handling
CMD ["/opt/validator-api/bin/application.sh"]
