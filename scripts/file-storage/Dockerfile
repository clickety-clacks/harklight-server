FROM python:3.12-slim
RUN pip install --no-cache-dir 'moto[server]==5.1.20'
ENTRYPOINT ["moto_server", "-H", "0.0.0.0", "-p", "5000"]
