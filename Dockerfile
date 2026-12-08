# Operator-supplied SSL files (keystore and ssl.ini). Empty unless overridden with
# --build-context ssl-config=/path/to/dir. See docs/Docker_Instructions.md.
FROM scratch AS ssl-config

FROM maven:3.9.16-eclipse-temurin-8-noble AS mvn-build
COPY . /root
WORKDIR /root/fedgov-cv-lib-asn1c
RUN ./build_jni.sh --clean
WORKDIR /root
ARG USE_SSL
RUN ./build.sh

# Update the web.xml based on SSL selection
RUN if [ "$USE_SSL" = "true" ]; then \
        export SECURITY_CONSTRAINT="<security-constraint><web-resource-collection><web-resource-name>Everything</web-resource-name><url-pattern>/*</url-pattern></web-resource-collection><user-data-constraint><transport-guarantee>CONFIDENTIAL</transport-guarantee></user-data-constraint></security-constraint>"; \
    else \
        export SECURITY_CONSTRAINT=""; \
    fi && \
    envsubst '$SECURITY_CONSTRAINT' < /root/root/WEB-INF/web.xml > /tmp/web.xml.tmp && \
    mv /tmp/web.xml.tmp /root/root/WEB-INF/web.xml && \
    envsubst '$SECURITY_CONSTRAINT' < /root/fedgov-cv-TIMcreator-webapp/src/main/webapp/WEB-INF/web.xml > /tmp/web.xml.tmp && \
    mv /tmp/web.xml.tmp /root/fedgov-cv-TIMcreator-webapp/src/main/webapp/WEB-INF/web.xml && \
    envsubst '$SECURITY_CONSTRAINT' < /root/fedgov-cv-ISDcreator-webapp/src/main/webapp/WEB-INF/web.xml > /tmp/web.xml.tmp && \
    mv /tmp/web.xml.tmp /root/fedgov-cv-ISDcreator-webapp/src/main/webapp/WEB-INF/web.xml

FROM jetty:9.4.58-jre8
ARG USE_SSL
USER root
ARG BUILD_DATE
ARG VCS_REF
ARG VERSION

LABEL org.opencontainers.image.title="connectedvcs-tools"
LABEL org.opencontainers.image.description="Image for USDOT FHWA ConnectedVCS Tools"
LABEL org.opencontainers.image.vendor="Leidos"
LABEL org.opencontainers.image.version=${VERSION}
LABEL org.opencontainers.image.source="https://github.com/usdot-fhwa-stol/connectedvcs-tools"
LABEL org.opencontainers.image.revision=${VCS_REF}
LABEL org.opencontainers.image.created=${BUILD_DATE}
LABEL org.opencontainers.image.base.name="docker.io/library/jetty:9.4.58-jre8"

# Install GDAL for georeferencing service and stol-j2735 runtime dependency
RUN apt-get update && \
    apt-get upgrade -y --no-install-recommends && \
    apt-get install -y --no-install-recommends gdal-bin curl ca-certificates gnupg && \
    curl -fsSL https://raw.githubusercontent.com/usdot-fhwa-stol/actions/main/add-stol-apt-repository/stol-apt-repository.gpg \
        -o /usr/share/keyrings/stol-apt-repository.gpg && \
    chmod a+r /usr/share/keyrings/stol-apt-repository.gpg && \
    echo "deb [signed-by=/usr/share/keyrings/stol-apt-repository.gpg] https://s3.amazonaws.com/stol-apt-repository develop focal" \
        > /etc/apt/sources.list.d/stol-apt-repository.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends stol-j2735-2024-1 && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Create lib directory and set permissions early
RUN mkdir -p /var/lib/jetty/webapps/lib && \
    chown root:jetty /var/lib/jetty/webapps && \
    chmod 755 /var/lib/jetty/webapps

# Install the generated WAR files with chown to jetty user
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-ISDcreator-webapp/target/isd.war /var/lib/jetty/webapps
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-TIMcreator-webapp/target/tim.war /var/lib/jetty/webapps
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-message-validator-webapp/target/validator.war /var/lib/jetty/webapps
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/private-resources.war /var/lib/jetty/webapps
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/root.war /var/lib/jetty/webapps
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-map-services-proxy/target/*.war /var/lib/jetty/webapps/msp.war
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-map-georeferencing/target/*.war /var/lib/jetty/webapps/georef.war

# Copy the consolidated asn1c JNI library with chown to jetty user.
# NativeLoadLibrary now loads this from the classpath (bundled inside each
# WAR's WEB-INF/lib), so this copy is not required for encoding/decoding to
# work, but is kept as a reference/fallback artifact on disk.
COPY --from=mvn-build --chown=root:jetty --chmod=755 /root/fedgov-cv-lib-asn1c/lib/libasn1c_jni.so /var/lib/jetty/webapps/lib/

ENV LD_LIBRARY_PATH=/var/lib/jetty/webapps/lib:/opt/carma/lib
RUN ldconfig

# Prepare Jetty base and restrict write access to config
WORKDIR /var/lib/jetty
RUN mkdir -p /var/lib/jetty/etc /var/lib/jetty/start.d /var/lib/jetty/logs /var/lib/jetty/tmp /var/lib/jetty/work && \
    # Ensure config dirs are owned by root and not writable by jetty
    chown -R root:root /var/lib/jetty/etc /var/lib/jetty/start.d && \
    chmod -R 755 /var/lib/jetty/etc /var/lib/jetty/start.d && \
    # Allow runtime writes only to these dirs
    chown -R jetty:jetty /var/lib/jetty/logs /var/lib/jetty/tmp /var/lib/jetty/work && \
    chmod -R 750 /var/lib/jetty/logs /var/lib/jetty/tmp /var/lib/jetty/work

# Create Jetty base structure and modules as root, then lock down
RUN echo 'log4j2.version=2.23.1' >> /var/lib/jetty/start.d/logging-log4j2.ini && \
    java -jar "$JETTY_HOME"/start.jar --create-files

# Conditionally add SSL or non-SSL based on the USE_SSL environment variable.
# SSL files are bind-mounted from the ssl-config build context so they never
# land in an image layer; they are validated and installed root:jetty 640.
RUN --mount=type=bind,from=ssl-config,target=/run/ssl-config \
    --mount=type=bind,source=docker/install-ssl-config.sh,target=/run/install-ssl-config.sh \
    if [ "$USE_SSL" = "true" ]; then \
        java -jar "$JETTY_HOME"/start.jar --add-to-start=https; \
    else \
        java -jar "$JETTY_HOME"/start.jar --add-to-start=http; \
    fi && \
    # After creating config, ensure config remains read-only and runtime dirs writable
    chown -R root:root /var/lib/jetty/etc /var/lib/jetty/start.d && \
    chmod -R 755 /var/lib/jetty/etc /var/lib/jetty/start.d && \
    chown -R jetty:jetty /var/lib/jetty/logs /var/lib/jetty/tmp /var/lib/jetty/work && \
    chmod -R 750 /var/lib/jetty/logs /var/lib/jetty/tmp /var/lib/jetty/work && \
    if [ "$USE_SSL" = "true" ]; then \
        sh /run/install-ssl-config.sh /run/ssl-config; \
    fi

# Drop privileges for runtime
USER jetty
