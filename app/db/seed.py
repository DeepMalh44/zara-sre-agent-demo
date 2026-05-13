"""Seed script: populates PostgreSQL (customers) and Cosmos DB (products)."""
import os, json, sys, argparse
import psycopg2
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
from azure.cosmos import CosmosClient

def get_kv_secret(kv_name, secret_name):
    credential = DefaultAzureCredential()
    client = SecretClient(vault_url=f"https://{kv_name}.vault.azure.net", credential=credential)
    return client.get_secret(secret_name).value

CUSTOMERS = [
    {"id": "cust-001", "name": "Contoso Ltd", "email": "orders@contoso.com"},
    {"id": "cust-002", "name": "Fabrikam Inc", "email": "purchasing@fabrikam.com"},
    {"id": "cust-003", "name": "Northwind Traders", "email": "supply@northwind.com"},
    {"id": "cust-004", "name": "Adventure Works", "email": "ops@adventureworks.com"},
    {"id": "cust-005", "name": "Tailspin Toys", "email": "orders@tailspin.com"},
]

PRODUCTS = [
    {"id": "prod-001", "name": "Azure VM Scale Set Guide", "category": "Books", "basePrice": 49.99, "categoryId": "cat-books"},
    {"id": "prod-002", "name": "Kubernetes Cookbook", "category": "Books", "basePrice": 39.99, "categoryId": "cat-books"},
    {"id": "prod-003", "name": "Cloud Architecture Patterns", "category": "Books", "basePrice": 54.99, "categoryId": "cat-books"},
    {"id": "prod-004", "name": "DevOps Handbook", "category": "Books", "basePrice": 44.99, "categoryId": "cat-books"},
    {"id": "prod-005", "name": "Site Reliability Engineering", "category": "Books", "basePrice": 59.99, "categoryId": "cat-books"},
    {"id": "prod-006", "name": "Azure Certification Voucher", "category": "Training", "basePrice": 165.00, "categoryId": "cat-training"},
    {"id": "prod-007", "name": "K8s Training Workshop (3-day)", "category": "Training", "basePrice": 2500.00, "categoryId": "cat-training"},
    {"id": "prod-008", "name": "Cloud Migration Assessment", "category": "Services", "basePrice": 5000.00, "categoryId": "cat-services"},
    {"id": "prod-009", "name": "Well-Architected Review", "category": "Services", "basePrice": 3500.00, "categoryId": "cat-services"},
    {"id": "prod-010", "name": "SRE Agent Setup Package", "category": "Services", "basePrice": 7500.00, "categoryId": "cat-services"},
]

CATEGORIES = [
    {"id": "cat-books", "categoryId": "cat-books", "name": "Books", "description": "Technical books and guides"},
    {"id": "cat-training", "categoryId": "cat-training", "name": "Training", "description": "Courses and certifications"},
    {"id": "cat-services", "categoryId": "cat-services", "name": "Services", "description": "Professional services"},
]

def seed_postgres(conn_str):
    print("Seeding PostgreSQL...")
    conn = psycopg2.connect(conn_str)
    conn.autocommit = True
    with conn.cursor() as cur:
        # Create schema
        schema_path = os.path.join(os.path.dirname(__file__), "schema.sql")
        with open(schema_path) as f:
            cur.execute(f.read())

        # Insert customers
        for c in CUSTOMERS:
            cur.execute(
                "INSERT INTO customers (id, name, email) VALUES (%s, %s, %s) ON CONFLICT (id) DO NOTHING",
                (c["id"], c["name"], c["email"])
            )
        print(f"  Inserted {len(CUSTOMERS)} customers")
    conn.close()

def seed_cosmos(conn_str):
    print("Seeding Cosmos DB...")
    client = CosmosClient.from_connection_string(conn_str)
    db = client.get_database_client("catalog")

    # Products
    container = db.get_container_client("products")
    for p in PRODUCTS:
        container.upsert_item(p)
    print(f"  Inserted {len(PRODUCTS)} products")

    # Categories
    container = db.get_container_client("categories")
    for c in CATEGORIES:
        container.upsert_item(c)
    print(f"  Inserted {len(CATEGORIES)} categories")

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--key-vault", required=True, help="Key Vault name")
    args = parser.parse_args()

    pg_conn = get_kv_secret(args.key_vault, "postgres-connection-string")
    cosmos_conn = get_kv_secret(args.key_vault, "cosmos-connection-string")

    seed_postgres(pg_conn)
    seed_cosmos(cosmos_conn)
    print("Seeding complete!")

if __name__ == "__main__":
    main()
