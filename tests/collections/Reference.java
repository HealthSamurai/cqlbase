import ca.uhn.fhir.context.FhirContext;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.*;
import org.apache.commons.lang3.tuple.Pair;
import org.cqframework.cql.cql2elm.*;
import org.hl7.elm.r1.FunctionDef;
import org.hl7.elm.r1.VersionedIdentifier;
import org.hl7.fhir.r4.model.*;
import org.opencds.cqf.cql.engine.data.CompositeDataProvider;
import org.opencds.cqf.cql.engine.execution.CqlEngine;
import org.opencds.cqf.cql.engine.execution.Environment;
import org.opencds.cqf.cql.engine.fhir.model.R4FhirModelResolver;
import org.opencds.cqf.cql.engine.retrieve.RetrieveProvider;
import org.opencds.cqf.cql.engine.runtime.Code;
import org.opencds.cqf.cql.engine.runtime.Interval;

/**
 * Evaluate CQL with the CQFramework Java engine. Never reads the expected answers.
 * Arguments: CQL_DIR LIBRARY,LIBRARY then pairs of INPUT.ndjson OUTPUT.json. Input order is preserved.
 */
public class Reference {
    static final ObjectMapper JSON = new ObjectMapper();
    static final ca.uhn.fhir.parser.IParser FHIR = FhirContext.forR4Cached().newJsonParser();

    /** One patient's resources. The code filter is ours, so ReferenceChecks.cql repeats it in CQL. */
    record Retrieve(List<Resource> resources) implements RetrieveProvider {
        @Override public Iterable<Object> retrieve(
                String context, String contextPath, Object contextValue, String dataType, String templateId,
                String codePath, Iterable<Code> codes, String valueSet, String datePath, String dateLowPath,
                String dateHighPath, Interval dateRange) {
            if (valueSet != null || dateRange != null) throw new UnsupportedOperationException("Retrieve filter");
            var result = new ArrayList<Object>();
            for (var resource : resources) {
                if (!resource.fhirType().equals(dataType)) continue;
                if (codes == null || matches(resource, codePath, codes)) result.add(resource);
            }
            return result;
        }

        static boolean matches(Resource resource, String codePath, Iterable<Code> codes) {
            if (!(resource instanceof Observation o) || !"code".equals(codePath)) {
                throw new UnsupportedOperationException(resource.fhirType() + "." + codePath);
            }
            for (var code : codes) {
                for (var coding : o.getCode().getCoding()) {
                    if (code.getCode().equals(coding.getCode()) && code.getSystem().equals(coding.getSystem())) return true;
                }
            }
            return false;
        }
    }

    static Object plain(Object value) throws IOException {
        if (value == null || value instanceof String) return value;
        if (value instanceof Resource r) return JSON.readTree(FHIR.encodeResourceToString(r));
        if (value instanceof Iterable<?> many) {
            var result = new ArrayList<>();
            for (var item : many) result.add(plain(item));
            return result;
        }
        throw new IllegalArgumentException("Unexpected result type " + value.getClass());
    }

    static Map<String, List<Resource>> patients(Path file) throws IOException {
        var all = new ArrayList<Resource>();
        for (var line : Files.readAllLines(file)) all.add((Resource) FHIR.parseResource(line));
        var patients = new TreeMap<String, List<Resource>>();
        for (var r : all) if (r instanceof Patient) patients.put("Patient/" + r.getIdElement().getIdPart(), new ArrayList<>(List.of(r)));
        for (var r : all) {
            if (r instanceof Patient) continue;
            var subject = (org.hl7.fhir.r4.model.Reference) r.getNamedProperty("subject").getValues().get(0);
            patients.get(subject.getReference()).add(r);
        }
        return patients;
    }

    public static void main(String[] args) throws IOException {
        var libraries = new LibraryManager(new ModelManager(), CqlCompilerOptions.defaultOptions());
        libraries.getLibrarySourceLoader().registerProvider(new DefaultLibrarySourceProvider(Path.of(args[0])));
        var model = new R4FhirModelResolver();
        for (int pair = 2; pair < args.length; pair += 2) {
            var values = new TreeMap<String, Map<String, Object>>();
            for (var patient : patients(Path.of(args[pair])).entrySet()) {
                var id = patient.getKey().substring("Patient/".length());
                var provider = new CompositeDataProvider(model, new Retrieve(patient.getValue()));
                var engine = new CqlEngine(new Environment(libraries, Map.of("http://hl7.org/fhir", provider), null));
                for (var library : args[1].split(",")) {
                    var identifier = new VersionedIdentifier().withId(library);
                    var names = new LinkedHashSet<String>();
                    for (var definition : libraries.resolveLibrary(identifier).getLibrary().getStatements().getDef()) {
                        if (!(definition instanceof FunctionDef) && !definition.getName().equals("Patient")) names.add(definition.getName());
                    }
                    var result = engine.evaluate(identifier, names, Pair.of("Patient", id), null, null, null);
                    for (var name : names) {
                        values.computeIfAbsent(library + "." + name, key -> new TreeMap<>())
                                .put(id, plain(result.forExpression(name).value()));
                    }
                }
            }
            JSON.writeValue(Path.of(args[pair + 1]).toFile(), values);
        }
    }
}
