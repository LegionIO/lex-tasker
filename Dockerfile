FROM legionio/legion:latest
LABEL org.opencontainers.image.source="https://github.com/LegionIO/lex-tasker"

RUN mkdir -p /etc/legionio
RUN apk add --no-cache build-base tzdata postgresql-dev mysql-client mariadb-dev gcc git

COPY . ./
RUN TASKER_VERSION=$(ruby -Ilib -rlegion/extensions/tasker/version -e 'print Legion::Extensions::Tasker::VERSION') \
    && gem install lex-tasker --version "$TASKER_VERSION" --no-document --no-prerelease
CMD ["sh", "-c", "exec ruby --yjit \"$(command -v legionio)\""]
