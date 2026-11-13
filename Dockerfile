ARG RUBY_VERSION=3.2.2-jemalloc-bullseye
ARG BASE_IMAGE=quay.io/evl.ms/fullstaq-ruby:${RUBY_VERSION}-slim
FROM ${BASE_IMAGE}

ARG RAILS_ENV=production

ENV BUNDLE_SILENCE_ROOT_WARNING=1 \
    RAILS_ENV=$RAILS_ENV \
    RACK_ENV=$RAILS_ENV \
    RAILS_LOG_TO_STDOUT=true \
    BINDING="0.0.0.0" \
    BUNDLE_APP_CONFIG="$GEM_HOME" \
    BUNDLE_PATH="$GEM_HOME" \
    GEM_HOME=/usr/local/bundle \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    LD_PRELOAD="libjemalloc.so.2" \
    RUBY_YJIT_ENABLE="1" \
    PATH=$GEM_HOME/bin:$GEM_HOME/gems/bin:$PATH

WORKDIR /app

RUN apt-get update && apt-get install --no-install-recommends -y \
    build-essential git curl nano libyaml-dev libssl-dev libjemalloc2 \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/*

COPY Gemfile Gemfile.lock ./

RUN gem install bundler -v "2.4.10" && \
    if [ "${RAILS_ENV}" = "production" ]; then bundle config --local without "development test"; fi && \
    bundle install --jobs $(nproc) --retry 5 && \
    rm -rf $GEM_HOME/cache $GEM_HOME/ruby/*/cache

COPY . /app

RUN bundle exec bootsnap precompile app/ lib/

RUN SECRET_KEY_BASE_DUMMY=1 RAILS_ENV="${RAILS_ENV}" ./bin/rails assets:precompile

RUN useradd rails --create-home --shell /bin/bash && \
    mkdir -p log tmp/pids && \
    chown -R rails:rails log tmp

USER rails:rails

EXPOSE 3000

ENTRYPOINT ["/app/bin/docker-entrypoint"]
CMD ["./bin/rails", "server", "-b", "0.0.0.0"]
