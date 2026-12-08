# Elasticsearch (ES) Automations

I am using this repo as a base-line for work that I do and I need to automate due to frequent usage. You may use at your own risk.

## Docker

To install docker on a freshly installed Ubuntu:

```bash
./docker/ubuntu/install.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/docker/ubuntu/install.sh | bash
```

## Elasticsearch

To install Elasticsearch on a bare metal:

```bash
./elasticsearch/install/linux.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/install/linux.sh | bash
```
