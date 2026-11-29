# Core banking runtime image. Build the jar first: mvn -pl services/core-banking -am package
FROM eclipse-temurin:25-jre
# No extra packages: health checks use bash's /dev/tcp (ADR-0046), so the image needs no package archive.
RUN useradd --system --uid 10001 --home /app mfi
WORKDIR /app
COPY target/core-banking-*-exec.jar app.jar
USER 10001
EXPOSE 8080
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "/app/app.jar"]
