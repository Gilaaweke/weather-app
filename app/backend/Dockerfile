FROM python:3.13-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
# Amazon's CA bundle, so we can verify the database certificate
ADD --chmod=0444 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem rds-ca.pem
COPY main.py .
USER 10001
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
