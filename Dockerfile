# Start from Microsoft's official image that already has PowerShell 7 on Ubuntu 22.04
FROM mcr.microsoft.com/powershell:7.4-ubuntu-22.04

# Make /app the working folder inside the container (created if missing)
WORKDIR /app
# Copy the script and the URL list from your project folder into /app
COPY healthcheck.ps1 urls.txt ./

# Create a safe low-privilege user and give it ownership of /app
#   Create user "checker" (ID 10001), no home folder, cannot log in
#   Hand over ownership of /app so that user can read the files
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin checker \
    && chown -R checker:checker /app
# From here on, run everything as that low-privilege user, not root
USER 10001

# Set environment variables inside the container
#   Use /tmp as the home folder, since it is the only writable place
#   Turn off PowerShell's usage reporting to Microsoft
#   Turn off PowerShell's "new version available" check
ENV HOME=/tmp \
    POWERSHELL_TELEMETRY_OPTOUT=1 \
    POWERSHELL_UPDATECHECK=Off

# The command that always runs: start pwsh with no banner, no profile, and run our script
ENTRYPOINT ["pwsh", "-NoLogo", "-NoProfile", "-File", "/app/healthcheck.ps1"]
# Default arguments passed to the script: save the CSV and JSON reports under /tmp/out
CMD ["-CsvOut", "/tmp/out/results.csv", "-JsonOut", "/tmp/out/results.json"]
