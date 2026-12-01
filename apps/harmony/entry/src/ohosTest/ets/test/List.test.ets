import orbitSmokeTest from './OrbitSmoke.test';
import orbitStatePr1Test from './OrbitStatePr1.test';
import orbitPr3Test from './OrbitPr3.test';

export default function testsuite(): void {
  orbitSmokeTest();
  orbitStatePr1Test();
  orbitPr3Test();
}
