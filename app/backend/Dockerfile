FROM python:3.13-slim
WORKDIR /app
COPY requirements.txt .
# Remove pip afterwards: not needed at runtime, and its bundled libraries have known CVEs
RUN pip install --no-cache-dir -r requirements.txt && pip uninstall -y pip
# Amazon's CA bundle, so we can verify the database certificate
ADD --chmod=0444 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem rds-ca.pem
COPY main.py .
USER 10001
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
