import certifi
import requests

ca_bundle: str = certifi.where()
version: str = requests.__version__
