"""Enlaces directos firmados que caducan (UC Drive / Alibaba OSS, S3…).

Un servidor local imita al de UC Drive: ruta sin extensión, parámetros Expires y Signature,
video/mp4 con descargas parciales (Range) y 403 cuando el enlace caducó.
"""
import json
import pathlib
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from descargador import puente
from test_puente import HAY_YT_DLP, Recolector

CONTENIDO = bytes(range(256)) * 2000  # 512 000 bytes
RUTA = "/uWmGdZsN/783087281/6b21146e1af0f49915e24cca9ad70eb75dac890b/6b21146e6025f48456e64c128cd2d1a2359d7550"


class _ServidorOSS(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    rangos: list = []

    def log_message(self, *_):
        pass

    def do_GET(self):
        consulta = parse_qs(urlparse(self.path).query)
        if "Signature" not in consulta or int(consulta.get("Expires", ["0"])[0]) < time.time():
            cuerpo = b'<?xml version="1.0"?><Error><Code>AccessDenied</Code></Error>'
            self.send_response(403)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(cuerpo)))
            self.end_headers()
            self.wfile.write(cuerpo)
            return
        rango = self.headers.get("Range")
        _ServidorOSS.rangos.append(rango)
        inicio = int(rango[6:].split("-")[0]) if rango else 0
        trozo = CONTENIDO[inicio:]
        self.send_response(206 if rango else 200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(len(trozo)))
        if rango:
            self.send_header("Content-Range", f"bytes {inicio}-{len(CONTENIDO) - 1}/{len(CONTENIDO)}")
        self.end_headers()
        self.wfile.write(trozo)


class _Servidor(ThreadingHTTPServer):
    def handle_error(self, *_):
        pass  # yt-dlp cierra conexiones a medias al analizar: no es un fallo


@unittest.skipUnless(HAY_YT_DLP, "yt-dlp no está en sys.path")
class TestEnlaceFirmado(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.servidor = _Servidor(("127.0.0.1", 0), _ServidorOSS)
        threading.Thread(target=cls.servidor.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.servidor.shutdown()
        cls.servidor.server_close()

    def setUp(self):
        _ServidorOSS.rangos = []

    def enlace(self, expira, firma="ivbZz1%2BPMTVj2c"):
        puerto = self.servidor.server_address[1]
        return (f"http://127.0.0.1:{puerto}{RUTA}?Expires={expira}&OSSAccessKeyId=LTAI5t"
                f"&Signature={firma}&x-oss-traffic-limit=503316480")

    def peticion(self, url, carpeta):
        return {"url": url, "partes": [{"parte": "video", "formato": "mp4"}], "carpeta": carpeta}

    def test_analizaElEnlaceDirectoConTituloLegible(self):
        r = json.loads(puente.info(json.dumps({"url": self.enlace(int(time.time()) + 3600)}), 0, 0))
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["datos"]["titulo"], "Video")  # no "6b21146e6025f484…"
        mejor = next(o for o in r["datos"]["opciones"] if o["calidad"] == "mejor")
        self.assertTrue(mejor["disponible"])
        self.assertEqual(mejor["video"], "mp4")

    def test_continuaConUnEnlaceNuevoDelMismoArchivo(self):
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
            carpeta = pathlib.Path(tmp) / "salida"
            carpeta.mkdir()
            # Lo que deja una descarga cortada con el enlace anterior.
            (carpeta / "video-mp4.mp4.part").write_bytes(CONTENIDO[:200_000])
            nuevo = self.enlace(int(time.time()) + 7200, firma="OtraFirmaNueva")
            recolector = Recolector()  # guardarlo: si se libera, el callback de C apunta a nada
            r = json.loads(puente.descargar(json.dumps(self.peticion(nuevo, str(carpeta))), recolector.direccion, 0))
            self.assertTrue(r["ok"], r)
            self.assertEqual(pathlib.Path(r["datos"]["archivos"]["video"]).read_bytes(), CONTENIDO)
        self.assertIn("bytes=200000-", _ServidorOSS.rangos)  # pidió solo lo que faltaba

    def test_enlaceCaducadoAlAnalizar(self):
        r = json.loads(puente.info(json.dumps({"url": self.enlace(1000)}), 0, 0))
        self.assertFalse(r["ok"])
        self.assertEqual(r["error"]["codigo"], "enlace_caducado")

    def test_enlaceQueCaducaAntesDeDescargar(self):
        # Se analiza cuando aún vale; al descargar (análisis reutilizado) ya caducó.
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
            url = self.enlace(int(time.time()) + 2)
            self.assertTrue(json.loads(puente.info(json.dumps({"url": url}), 0, 0))["ok"])
            time.sleep(3)
            r = json.loads(puente.descargar(json.dumps(self.peticion(url, tmp)), 0, 0))
        self.assertFalse(r["ok"])
        self.assertEqual(r["error"]["codigo"], "enlace_caducado", r["error"]["mensaje"])


if __name__ == "__main__":
    unittest.main()
