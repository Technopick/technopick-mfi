package ke.co.technopick.mfi.core.web;

import org.springframework.http.ContentDisposition;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;

/** A PDF as a download, with its register reference in a header (ADR-0060). */
public final class PdfDownload {

    private PdfDownload() {
    }

    public static ResponseEntity<byte[]> of(byte[] pdf, String filename, String reference) {
        return ResponseEntity.ok()
            .header(HttpHeaders.CONTENT_DISPOSITION, ContentDisposition.attachment().filename(filename).build().toString())
            .header("X-Statement-Reference", reference)
            .header(HttpHeaders.ACCESS_CONTROL_EXPOSE_HEADERS, "X-Statement-Reference, Content-Disposition")
            .header(HttpHeaders.CACHE_CONTROL, "no-store")
            .contentType(MediaType.APPLICATION_PDF)
            .body(pdf);
    }
}
